#!/usr/bin/env bash
set -euo pipefail

# Tessane Node bootstrap script for Debian 13+ (trixie or newer).
# Usage:
#   install-node.sh [--token-stdin]   install the daemon and enroll this machine
#   install-node.sh --repair          reinstall the daemon of an enrolled Node
# The enrollment token is never accepted in arguments or environment: it is
# read from protected stdin (a prompt on a terminal, or the first stdin line).
# Configure TESSANE_INSTALL_ASSET_BASE_URL or TESSANE_RELEASES_REPO from environment.

log() { printf '[tessane-node] %s\n' "$*"; }
die() { printf '[tessane-node] ERROR: %s\n' "$*" >&2; exit 1; }

# Ed25519 public key (PEM) embedded at packaging time, or provisioned
# independently via TESSANE_INSTALL_TRUST_ROOT_FILE / TESSANE_RELEASE_TRUST_ROOT_PEM.
EMBEDDED_TRUST_ROOT_PEM=''
TRUST_ROOT_FILE="${TESSANE_INSTALL_TRUST_ROOT_FILE:-/etc/tessane/release-trust-root.pem}"
TRUST_ROOT_PEM="${TESSANE_RELEASE_TRUST_ROOT_PEM:-}"
TRUSTED_HOSTS="${TESSANE_INSTALL_TRUSTED_HOSTS:-github.com objects.githubusercontent.com release-assets.githubusercontent.com}"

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
INSTALL_PATH="/var/lib/tessane/bin/tessane-node"
LINK_PATH="/usr/local/bin/tessane-node"
MAKE_SHIM_PATH="/usr/local/bin/make"
SERVICE_NAME="tessane-node"
SERVICE_PATH="/etc/systemd/system/tessane-node.service"
TESSANE_ETC_DIR="/etc/tessane"
RELEASE_ENV_PATH="${TESSANE_ETC_DIR}/release.env"

REPAIR=0
TOKEN_STDIN=0
for arg in "$@"; do
  case "$arg" in
    --repair) REPAIR=1 ;;
    --token-stdin) TOKEN_STDIN=1 ;;
    *)
      die "usage: install-node.sh [--repair] [--token-stdin] (enrollment tokens are read from protected stdin, never arguments)"
      ;;
  esac
done
if [ "$REPAIR" -eq 1 ] && [ "$TOKEN_STDIN" -eq 1 ]; then
  die "usage: install-node.sh [--repair] [--token-stdin] (--repair takes no token)"
fi

OS_RELEASE_FILE="${TESSANE_INSTALL_OS_RELEASE_FILE:-/etc/os-release}"
if [ ! -r "$OS_RELEASE_FILE" ]; then
  die "/etc/os-release not found; Debian 13 or newer is required"
fi

. "$OS_RELEASE_FILE"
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

for tool in curl openssl sha256sum od; do
  command -v "$tool" >/dev/null 2>&1 || die "${tool} is required to verify the signed release before installation"
done

url_host() {
  local rest="${1#*://}"
  rest="${rest%%/*}"
  rest="${rest%%\?*}"
  rest="${rest##*@}"
  printf '%s' "${rest%%:*}"
}

check_trusted_url() {
  local url="$1" host
  case "$url" in
    https://*) ;;
    *) die "refusing non-HTTPS release destination" ;;
  esac
  case "${url#https://}" in
    *@*) die "release destination must not contain credentials" ;;
  esac
  case "$url" in
    *' '*|*$'\n'*|*$'\r'*) die "release destination is not a valid URL" ;;
  esac
  host="$(url_host "$url")"
  case " ${TRUSTED_HOSTS} " in
    *" ${host} "*) ;;
    *) die "untrusted release host: ${host}" ;;
  esac
}

check_trusted_url "${ASSET_BASE_URL}/"

download_to() {
  local url="$1" out="$2" failure="${3:-download failed for a trusted release resource}" effective rc
  check_trusted_url "$url"
  set +e
  effective="$(curl --fail --silent --show-error \
    --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --location --max-redirs 3 --retry 3 --max-time 180 \
    --write-out '%{url_effective}' -o "$out" "$url")"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || die "$failure"
  check_trusted_url "$effective"
}

TMPDIR="$(mktemp -d)"
cleanup() {
  rm -rf "$TMPDIR"
}
trap cleanup EXIT
chmod 0700 "$TMPDIR"

prepare_trust_root() {
  local pem="$TRUST_ROOT_PEM"
  if [ -z "$pem" ] && [ -n "$EMBEDDED_TRUST_ROOT_PEM" ]; then
    pem="$EMBEDDED_TRUST_ROOT_PEM"
  fi
  if [ -z "$pem" ] && [ -s "$TRUST_ROOT_FILE" ]; then
    pem="$(cat "$TRUST_ROOT_FILE")"
  fi
  [ -n "$pem" ] || die "release trust root is not provisioned; install ${TRUST_ROOT_FILE} or set TESSANE_RELEASE_TRUST_ROOT_PEM"
  printf '%s\n' "$pem" > "${TMPDIR}/trust-root.pem"
  chmod 0600 "${TMPDIR}/trust-root.pem"
  if ! openssl pkey -pubin -in "${TMPDIR}/trust-root.pem" -noout >/dev/null 2>&1; then
    die "release trust root is not a valid public key"
  fi
  local der
  der="$(openssl pkey -pubin -in "${TMPDIR}/trust-root.pem" -outform DER 2>/dev/null | od -An -v -tx1 | tr -d ' \n')"
  if ! [[ "$der" =~ ^302a300506032b6570032100([0-9a-f]{64})$ ]]; then
    die "release trust root must be an Ed25519 public key"
  fi
  TRUST_ROOT_HEX="${BASH_REMATCH[1]}"
}

prepare_trust_root

log "downloading signed release metadata"
download_to "${ASSET_BASE_URL}/release-metadata.json" "${TMPDIR}/release-metadata.json"
download_to "${ASSET_BASE_URL}/release-metadata.json.sig" "${TMPDIR}/release-metadata.json.sig" "release metadata signature verification failed"

if ! openssl pkeyutl -verify -pubin -inkey "${TMPDIR}/trust-root.pem" -rawin \
  -in "${TMPDIR}/release-metadata.json" \
  -sigfile "${TMPDIR}/release-metadata.json.sig" >/dev/null 2>&1; then
  die "release metadata signature verification failed"
fi
log "release metadata signature verified"

ASSET_NAME="tessane-node-linux-${ARCH}"
metadata_line="$(grep -F "\"name\": \"${ASSET_NAME}\"" "${TMPDIR}/release-metadata.json" || true)"
metadata_matches="$(printf '%s\n' "$metadata_line" | grep -c "\"name\": \"${ASSET_NAME}\"" || true)"
[ "$metadata_matches" -eq 1 ] || die "release metadata has no unique entry for ${ASSET_NAME}"
EXPECTED_SHA="$(printf '%s' "$metadata_line" | sed -n 's/.*"sha256": "\([0-9a-f]\{64\}\)".*/\1/p')"
EXPECTED_SIZE="$(printf '%s' "$metadata_line" | sed -n 's/.*"size": \([0-9][0-9]*\).*/\1/p')"
[ -n "$EXPECTED_SHA" ] && [ -n "$EXPECTED_SIZE" ] || die "release metadata entry for ${ASSET_NAME} is invalid"

log "downloading ${ASSET_NAME}"
download_to "${ASSET_BASE_URL}/${ASSET_NAME}" "${TMPDIR}/${ASSET_NAME}"

ACTUAL_SIZE="$(wc -c < "${TMPDIR}/${ASSET_NAME}" | tr -d ' ')"
if [ "$ACTUAL_SIZE" != "$EXPECTED_SIZE" ]; then
  die "size verification failed for ${ASSET_NAME}"
fi
ACTUAL_SHA="$(sha256sum "${TMPDIR}/${ASSET_NAME}" | awk '{print $1}')"
if [ "$ACTUAL_SHA" != "$EXPECTED_SHA" ]; then
  die "checksum verification failed for ${ASSET_NAME}"
fi
log "signed release metadata, size and checksum verified"

if [ "${EUID:-$(id -u)}" -ne 0 ]; then
  die "must be run as root (use sudo)"
fi

if [ "$REPAIR" -eq 1 ]; then
  [ -s "${TESSANE_ETC_DIR}/credentials.json" ] || die "no enrolled Node on this machine; enroll it from Swarm"
  [ -n "$RELEASES_REPO" ] || die "TESSANE_RELEASES_REPO is required to repair a Node"
else
  TOKEN=""
  if [ -t 0 ]; then
    printf 'Enrollment token: ' >&2
    IFS= read -rs TOKEN
    printf '\n' >&2
  else
    IFS= read -r TOKEN || true
  fi
  [ -n "$TOKEN" ] || die "enrollment token is required on protected stdin"
fi

export DEBIAN_FRONTEND=noninteractive
missing_packages=()
for pkg in curl ca-certificates openssl tmux util-linux passwd make; do
  if ! dpkg -s "$pkg" >/dev/null 2>&1; then
    missing_packages+=("$pkg")
  fi
done
if [ "${#missing_packages[@]}" -gt 0 ]; then
  log "installing base packages: ${missing_packages[*]}"
  apt-get update -y
  apt-get install -y --no-install-recommends "${missing_packages[@]}"
fi
cat > "$MAKE_SHIM_PATH" <<'SHIM'
#!/bin/sh
exec /usr/bin/make SHELL=/bin/bash "$@"
SHIM
chmod 0755 "$MAKE_SHIM_PATH"

ensure_accounts_and_dirs() {
  if ! getent group tessane >/dev/null 2>&1; then
    groupadd --system tessane
  fi
  if ! id -u tessane >/dev/null 2>&1; then
    useradd --system --gid tessane --home-dir /var/lib/tessane \
      --no-create-home --shell /usr/sbin/nologin tessane
  fi
  if ! getent group tessane-session >/dev/null 2>&1; then
    groupadd --system tessane-session
  fi
  if ! id -u tessane-session >/dev/null 2>&1; then
    useradd --system --gid tessane-session \
      --home-dir /var/lib/tessane/sessions/tessane-session \
      --no-create-home --shell /usr/sbin/nologin tessane-session
  fi
  install -d -m 0711 -o tessane -g tessane /var/lib/tessane
  install -d -m 0750 -o tessane -g tessane /var/lib/tessane/bin
  install -d -m 0711 -o tessane -g tessane /var/lib/tessane/sessions
  install -d -m 0700 -o tessane-session -g tessane-session \
    /var/lib/tessane/sessions/tessane-session
  install -d -m 2770 -o tessane -g tessane-session /srv/tessane /srv/tessane/workspaces
  install -d -m 0750 -o tessane -g tessane /run/tessane
  install -d -m 0700 -o tessane -g tessane "$TESSANE_ETC_DIR"
}

ensure_accounts_and_dirs
install -m 0755 -o tessane -g tessane "${TMPDIR}/${ASSET_NAME}" "$INSTALL_PATH"
ln -sfn "$INSTALL_PATH" "$LINK_PATH"

cat > "$SERVICE_PATH" <<'UNIT'
[Unit]
Description=Tessane Node daemon
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=notify
NotifyAccess=main
# Dedicated unprivileged daemon account. Sessions drop to the separate
# TESSANE_NODE_SESSION_USER account using the ambient capabilities below;
# CAP_CHOWN/CAP_DAC_OVERRIDE let the daemon prepare private per-session dirs.
User=tessane
Group=tessane
AmbientCapabilities=CAP_SETUID CAP_SETGID CAP_CHOWN CAP_DAC_OVERRIDE
CapabilityBoundingSet=CAP_SETUID CAP_SETGID CAP_CHOWN CAP_DAC_OVERRIDE
Environment=HOME=/var/lib/tessane
Environment=TESSANE_NODE_SESSION_USER=tessane-session
Environment=TESSANE_NODE_SESSION_GROUP=tessane-session
Environment=TESSANE_NODE_ALLOW_SECRET_AUTH=true
EnvironmentFile=-/etc/tessane/release.env
WorkingDirectory=/var/lib/tessane
ExecStart=/var/lib/tessane/bin/tessane-node run
Restart=always
RestartSec=5
WatchdogSec=60
TimeoutStopSec=20
LimitNOFILE=65536
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
PrivateDevices=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictSUIDSGID=true
RestrictRealtime=true
LockPersonality=true
ReadWritePaths=/var/lib/tessane /srv/tessane /run/tessane /etc/tessane

[Install]
WantedBy=multi-user.target
UNIT
chmod 0644 "$SERVICE_PATH"
HAS_SYSTEMD=0
if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
  HAS_SYSTEMD=1
  systemctl daemon-reload
fi

release_env_tmp="$(mktemp)"
{
  if [ -n "$RELEASES_REPO" ]; then
    printf 'TESSANE_RELEASE_REPO=%s\n' "$RELEASES_REPO"
  fi
  printf 'TESSANE_RELEASE_PUBLIC_KEY=%s\n' "$TRUST_ROOT_HEX"
} > "$release_env_tmp"
install -o tessane -g tessane -m 0600 "$release_env_tmp" "$RELEASE_ENV_PATH"
rm -f "$release_env_tmp"
if [ -n "$RELEASES_REPO" ]; then
  export TESSANE_RELEASE_REPO="$RELEASES_REPO"
else
  log "warning: TESSANE_RELEASES_REPO is not set; this Node cannot check for updates"
fi

if [ "$REPAIR" -eq 0 ]; then
  if [ -z "${TESSANE_API_URL:-}" ]; then
    die "TESSANE_API_URL is required"
  fi
  if ! "$INSTALL_PATH" enroll --help 2>&1 | grep -q -- '--token-stdin'; then
    die "installed tessane-node does not support protected stdin enrollment; refusing to pass the token in arguments or environment"
  fi
  OLD_NODE_ID=""
  OLD_NODE_SECRET=""
  CREDENTIALS_PATH="${TESSANE_ETC_DIR}/credentials.json"
  if [ -r "$CREDENTIALS_PATH" ]; then
    OLD_NODE_ID="$(sed -n 's/.*"node_id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$CREDENTIALS_PATH" | head -n 1 || true)"
    OLD_NODE_SECRET="$(sed -n 's/.*"node_secret"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$CREDENTIALS_PATH" | head -n 1 || true)"
  fi
  log "enrolling node against API ${TESSANE_API_URL}"
  printf '%s\n' "$TOKEN" | runuser -u tessane -- env HOME=/var/lib/tessane \
    TESSANE_ETC_DIR="$TESSANE_ETC_DIR" TESSANE_API_URL="$TESSANE_API_URL" \
    "$INSTALL_PATH" enroll --token-stdin
  unset TOKEN
  NEW_NODE_ID=""
  if [ -r "$CREDENTIALS_PATH" ]; then
    NEW_NODE_ID="$(sed -n 's/.*"node_id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$CREDENTIALS_PATH" | head -n 1 || true)"
  fi
  if [ -n "$OLD_NODE_ID" ] && [ "$OLD_NODE_ID" != "$NEW_NODE_ID" ]; then
    log "revoking previous node enrollment"
    if ! printf '{"node_id":"%s","node_secret":"%s"}\n' "$OLD_NODE_ID" "$OLD_NODE_SECRET" \
      | curl --silent --show-error --fail --connect-timeout 10 --max-time 20 \
        -H 'Content-Type: application/json' --data-binary @- \
        "${TESSANE_API_URL%/}/api/v1/node/revoke/" >/dev/null; then
      log "warning: failed to revoke previous node enrollment; its auth may still be active"
    fi
  fi
  unset OLD_NODE_SECRET OLD_NODE_ID NEW_NODE_ID
fi

if [ "$HAS_SYSTEMD" -eq 1 ]; then
  log "starting ${SERVICE_NAME}"
  systemctl enable "$SERVICE_NAME" >/dev/null 2>&1 || true
  systemctl restart "$SERVICE_NAME"
  if ! systemctl is-active --quiet "$SERVICE_NAME"; then
    log "warning: ${SERVICE_NAME} is not active yet (check journalctl -u ${SERVICE_NAME})"
  fi
else
  # /proc instead of pkill: slim images ship without procps.
  for exe in /proc/[0-9]*/exe; do
    case "$(readlink "$exe" 2>/dev/null || true)" in
      "$INSTALL_PATH"|"$INSTALL_PATH (deleted)"|"$LINK_PATH"|"$LINK_PATH (deleted)")
        pid="${exe#/proc/}"
        kill "${pid%/exe}" 2>/dev/null || true
        ;;
    esac
  done
  log "systemd is not running; starting tessane-node in the background"
  nohup env HOME=/root TESSANE_ETC_DIR="$TESSANE_ETC_DIR" "$INSTALL_PATH" run >/dev/null 2>&1 &
fi

log "installation complete"
