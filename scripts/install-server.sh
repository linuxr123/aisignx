#!/usr/bin/env bash
# Install the AiSignX server as a service that starts with the computer (Linux with systemd, macOS).
#
#   sudo ./scripts/install-server.sh                 install, or upgrade an existing install
#   sudo ./scripts/install-server.sh --port 8080     plain HTTP on another port
#   sudo ./scripts/install-server.sh --https-port 0  a new install without built-in HTTPS (default: 8443)
#   sudo ./scripts/install-server.sh --uninstall     remove the service and program (keeps your data)
#   sudo ./scripts/install-server.sh --uninstall --purge   ... and delete the data too
#
# A new install serves HTTPS itself on port 8443 with the server's own certificate authority (AISIGNX_HTTPS_PORT in the
# settings file; plain HTTP then gives other devices only the install link, downloads, /ca.crt and /healthz).
# An upgrade keeps the settings it has. With --https, nginx serves HTTPS instead (docs/https.md).
# At the end it prints a one-time link to the setup wizard (valid 24 hours). A new link later: sudo /opt/aisignx/setup-link.sh
#
# Run it from the AiSignX folder (the one that contains server/), or point --source at one.
# It is safe to run again: it upgrades in place, backs up the database first, and keeps your data.
# Docker users do not need this: see docs/docker.md.
set -euo pipefail

PORT=5000
HTTPS_PORT=8443   # built-in HTTPS for a new install (0 = none); an existing settings file keeps its own
HOST=0.0.0.0
YES=0
UNINSTALL=0
PURGE=0
START=1
OPEN_FIREWALL=0
SOURCE=""
PREFIX=""
DATA=""
SERVICE_USER=""
HTTPS=0   # --https: also run setup-nginx.sh at the end (nginx + HTTPS)

usage() { sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    --port) PORT="${2:?--port needs a number}"; shift 2 ;;
    --https-port) HTTPS_PORT="${2:?--https-port needs a number}"; shift 2 ;;
    --host) HOST="${2:?--host needs an address}"; shift 2 ;;
    --source) SOURCE="${2:?--source needs a folder}"; shift 2 ;;
    --prefix) PREFIX="${2:?--prefix needs a folder}"; shift 2 ;;
    --data-dir) DATA="${2:?--data-dir needs a folder}"; shift 2 ;;
    --user) SERVICE_USER="${2:?--user needs a name}"; shift 2 ;;
    --no-start) START=0; shift ;;
    --https) HTTPS=1; shift ;;
    --open-firewall) OPEN_FIREWALL=1; shift ;;
    --uninstall) UNINSTALL=1; shift ;;
    --purge) PURGE=1; shift ;;
    -y|--yes) YES=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

step() { printf '\n\033[36m==> %s\033[0m\n' "$1"; }
ok()   { printf '    \033[32m%s\033[0m\n' "$1"; }
warn() { printf '    \033[33m%s\033[0m\n' "$1"; }
die()  { printf '\033[31mError: %s\033[0m\n' "$1" >&2; exit 1; }

[[ "$PORT" =~ ^[0-9]+$ ]] && (( PORT >= 1 && PORT <= 65535 )) || die "--port must be a number from 1 to 65535."
[[ "$HTTPS_PORT" =~ ^[0-9]+$ ]] && (( HTTPS_PORT <= 65535 && HTTPS_PORT != PORT )) || die "--https-port must be 0 (none) or a port other than --port."
[[ $HTTPS -eq 1 ]] && HTTPS_PORT=0   # nginx serves HTTPS (setup-nginx.sh); no second HTTPS listener in the server

# --- Where we are -------------------------------------------------------------------------
OS="$(uname -s)"
case "$OS" in
  Linux)  [[ -d /run/systemd/system ]] || die "This Linux does not use systemd. See docs/installing-the-server.md for a manual setup, or use Docker."
          : "${PREFIX:=/opt/aisignx}"; : "${DATA:=/var/lib/aisignx}"; : "${SERVICE_USER:=aisignx}" ;;
  Darwin) : "${PREFIX:=/usr/local/aisignx}"; : "${DATA:=/Library/Application Support/AiSignX}"; : "${SERVICE_USER:=_aisignx}" ;;
  *) die "Unsupported system: $OS (this script is for Linux and macOS; Windows has install-server.ps1)." ;;
esac
[[ $EUID -eq 0 ]] || die "Run this as root: sudo $0 $*"

APP="$PREFIX/app"; VENV="$PREFIX/venv"
ENV_FILE="/etc/aisignx/aisignx.env"
[[ "$OS" == "Darwin" ]] && ENV_FILE="$DATA/aisignx.env"
UNIT="/etc/systemd/system/aisignx.service"
PLIST="/Library/LaunchDaemons/com.aisignx.server.plist"
LABEL="com.aisignx.server"
LOG_DIR="$DATA/logs"
SETUP_LINK="$PREFIX/setup-link.sh"   # makes a new one-time setup link (written below)
NGINX_CONF="/etc/nginx/conf.d/aisignx.conf"   # written by setup-nginx.sh

service_stop() {
  if [[ "$OS" == "Linux" ]]; then systemctl stop aisignx 2>/dev/null || true
  else launchctl bootout "system/$LABEL" 2>/dev/null || launchctl unload "$PLIST" 2>/dev/null || true; fi
}

# --- Uninstall ----------------------------------------------------------------------------
if [[ $UNINSTALL -eq 1 ]]; then
  step "Removing the AiSignX service"
  service_stop
  if [[ "$OS" == "Linux" ]]; then
    systemctl disable aisignx 2>/dev/null || true
    rm -f "$UNIT"; systemctl daemon-reload || true
    rm -f "$ENV_FILE"; rmdir /etc/aisignx 2>/dev/null || true
  else
    rm -f "$PLIST"
  fi
  rm -rf "$APP" "$APP.prev" "$APP.new" "$VENV"; rm -f "$SETUP_LINK"; rmdir "$PREFIX" 2>/dev/null || true
  if [[ $PURGE -eq 1 ]]; then
    rm -rf "$DATA"
    if [[ "$OS" == "Linux" ]]; then userdel "$SERVICE_USER" 2>/dev/null || true
    else dscl . -delete "/Users/$SERVICE_USER" 2>/dev/null || true; fi
    ok "Removed the program, the service and all data."
  else
    ok "Removed the program and the service. Your data is still in $DATA (use --purge to delete it)."
  fi
  exit 0
fi

# --- Source -------------------------------------------------------------------------------
if [[ -z "$SOURCE" ]]; then SOURCE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"; fi
[[ -f "$SOURCE/server/wsgi.py" && -f "$SOURCE/server/requirements.txt" ]] || die "$SOURCE does not look like an AiSignX folder (no server/wsgi.py)."
VERSION="$(sed -n 's/^__version__ *= *"\(.*\)"/\1/p' "$SOURCE/server/aisignx/__init__.py" | head -1)"
UPGRADE=0; [[ -d "$APP" ]] && UPGRADE=1
step "AiSignX ${VERSION:-?}: $([[ $UPGRADE -eq 1 ]] && echo "upgrading" || echo "installing") into $PREFIX (data in $DATA)"

# --- Package manager and Python -----------------------------------------------------------
PM=""
for c in apt-get dnf pacman zypper brew; do command -v "$c" >/dev/null 2>&1 && { PM="$c"; break; }; done
confirm() { [[ $YES -eq 1 ]] && return 0; read -r -p "    $1 [Y/n] " a; [[ -z "$a" || "$a" =~ ^[Yy] ]]; }
pkg_install() {
  case "$PM" in
    apt-get) DEBIAN_FRONTEND=noninteractive apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y "$@" ;;
    dnf) dnf install -y "$@" ;;
    pacman) pacman -S --noconfirm "$@" ;;
    zypper) zypper --non-interactive install "$@" ;;
    brew) sudo -u "${SUDO_USER:-root}" brew install "$@" ;;
    *) return 1 ;;
  esac
}
find_python() {
  for c in python3.14 python3.13 python3.12 python3.11 python3.10 python3; do
    if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 10) else 1)' 2>/dev/null; then
      command -v "$c"; return 0
    fi
  done
  return 1
}
step "Python 3.10 or newer"
PY="$(find_python || true)"
if [[ -z "$PY" ]]; then
  warn "Python 3.10+ was not found."
  if [[ "$OS" == "Linux" && -n "$PM" ]] && confirm "Install Python with $PM?"; then
    case "$PM" in apt-get) pkg_install python3 python3-venv python3-pip ;; *) pkg_install python3 python3-pip ;; esac
  elif [[ "$OS" == "Darwin" && "$PM" == "brew" ]] && confirm "Install Python with Homebrew?"; then
    pkg_install python@3.12
  fi
  PY="$(find_python || true)"
  [[ -n "$PY" ]] || die "Install Python 3.10 or newer (macOS: brew install python) and run this again."
fi
ok "Using $PY ($("$PY" --version 2>&1))"
"$PY" -c 'import venv, ensurepip' 2>/dev/null || { [[ "$PM" == "apt-get" ]] && pkg_install python3-venv python3-pip; "$PY" -c 'import venv, ensurepip' || die "Python's venv module is missing (Debian/Ubuntu: apt install python3-venv)."; }

# --- Optional tools -----------------------------------------------------------------------
step "ffmpeg (video length and thumbnails) and a browser (web page previews)"
if ! command -v ffmpeg >/dev/null 2>&1; then
  warn "ffmpeg is missing: videos upload without a length or thumbnail."
  [[ -n "$PM" ]] && confirm "Install ffmpeg?" && pkg_install ffmpeg || true
fi
command -v ffmpeg >/dev/null 2>&1 && ok "ffmpeg found" || warn "Continuing without ffmpeg (install it later and restart the service)."
if ! { command -v chromium >/dev/null 2>&1 || command -v chromium-browser >/dev/null 2>&1 || command -v google-chrome >/dev/null 2>&1 || [[ -d "/Applications/Google Chrome.app" || -d "/Applications/Microsoft Edge.app" ]]; }; then
  warn "No Chromium, Chrome or Edge: web pages get a title card instead of a screenshot."
  if [[ "$OS" == "Linux" && -n "$PM" ]] && confirm "Install Chromium?"; then
    case "$PM" in apt-get) pkg_install chromium || pkg_install chromium-browser ;; dnf) pkg_install chromium ;; *) pkg_install chromium ;; esac || true
  fi
fi

# --- Service account ----------------------------------------------------------------------
step "Service account $SERVICE_USER"
if [[ "$OS" == "Linux" ]]; then
  id "$SERVICE_USER" >/dev/null 2>&1 || useradd --system --home-dir "$DATA" --shell /usr/sbin/nologin "$SERVICE_USER"
else
  if ! id "$SERVICE_USER" >/dev/null 2>&1; then
    uid=300; while dscl . -list /Users UniqueID | awk '{print $2}' | grep -qx "$uid"; do uid=$((uid + 1)); done
    dscl . -create "/Users/$SERVICE_USER"
    dscl . -create "/Users/$SERVICE_USER" UserShell /usr/bin/false
    dscl . -create "/Users/$SERVICE_USER" RealName "AiSignX server"
    dscl . -create "/Users/$SERVICE_USER" UniqueID "$uid"
    dscl . -create "/Users/$SERVICE_USER" PrimaryGroupID 20
    dscl . -create "/Users/$SERVICE_USER" NFSHomeDirectory /var/empty
    dscl . -create "/Users/$SERVICE_USER" IsHidden 1
  fi
fi
ok "$(id "$SERVICE_USER")"

# --- Program files (kept separate from the data so an upgrade never touches your media) ----
step "Program files"
service_stop
mkdir -p "$PREFIX" "$DATA/instance" "$DATA/uploads" "$DATA/backups" "$LOG_DIR" "$DATA/tls"
if [[ $UPGRADE -eq 1 && -d "$APP" && -x "$VENV/bin/flask" && -f "$DATA/instance/aisignx.db" ]]; then
  step "Backing up the database before upgrading"
  ( cd "$APP" && env AISIGNX_INSTANCE_DIR="$DATA/instance" AISIGNX_UPLOAD_DIR="$DATA/uploads" AISIGNX_BACKUP_DIR="$DATA/backups" AISIGNX_LOG_DIR="$LOG_DIR" \
      "$VENV/bin/flask" --app wsgi backup create 2>&1 | sed 's/^/    /' ) || warn "Could not make a backup; continuing (copy $DATA/instance by hand if unsure)."
fi
rm -rf "$APP.new"
mkdir -p "$APP.new"
( cd "$SOURCE/server" && tar --anchored --exclude='./.venv' --exclude='./instance' --exclude='./uploads' --exclude='./backups' --exclude='./logs' --exclude='./downloads' --exclude='./plugin-cache' --exclude='./tests' \
    --no-anchored --exclude='__pycache__' --exclude='*.pyc' --exclude='*.db' --exclude='*.db-*' --exclude='.env' --exclude='.pytest_cache' -cf - . ) | tar -xf - -C "$APP.new"
rm -rf "$APP.prev"; [[ -d "$APP" ]] && mv "$APP" "$APP.prev"
mv "$APP.new" "$APP"
ok "Copied the server to $APP"

step "Python environment"
[[ -x "$VENV/bin/python" ]] || "$PY" -m venv "$VENV"
# requirements.txt is a hashed lock (tools/lock-deps.ps1): every file pip downloads must match a pinned hash.
# pip itself is not upgraded here, so nothing unhashed comes from PyPI; any pip that ships with Python 3.10+ works.
"$VENV/bin/python" -m pip install --quiet --require-hashes -r "$APP/requirements.txt"
ok "Packages installed"

# --- Settings -----------------------------------------------------------------------------
step "Settings file $ENV_FILE"
mkdir -p "$(dirname "$ENV_FILE")"
if [[ ! -f "$ENV_FILE" ]]; then
  cat > "$ENV_FILE" <<EOF
# AiSignX server settings (see docs/deployment.md for every option). Restart the service after editing:
#   Linux: sudo systemctl restart aisignx    macOS: sudo launchctl kickstart -k system/$LABEL
AISIGNX_INSTANCE_DIR=$DATA/instance
AISIGNX_UPLOAD_DIR=$DATA/uploads
AISIGNX_BACKUP_DIR=$DATA/backups
AISIGNX_LOG_DIR=$LOG_DIR
$(if (( HTTPS_PORT > 0 )); then printf '%s\n' \
  "# Built-in HTTPS with the server's own certificate authority (docs/https.md). Plain HTTP on port $PORT then gives" \
  "# other devices only the install link, checksum-checked downloads, /ca.crt and /healthz." \
  "# AISIGNX_LAN_HTTP=full lets screens use plain HTTP for everything." \
  "AISIGNX_HTTPS_PORT=$HTTPS_PORT"
else echo "# AISIGNX_SECURE_COOKIES=1        # turn on when you serve over HTTPS (docs/https.md)"; fi)
# AISIGNX_MAX_UPLOAD_MB=2048
EOF
  ok "Created"
else
  ok "Kept your existing settings"
fi
chmod 0640 "$ENV_FILE"
# The HTTPS port the server itself serves (from the settings file, new or kept), or 0.
env_value() { sed -nE "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*\"?([^\"]*)\"?[[:space:]]*\$/\1/p" "$ENV_FILE" | tail -n 1; }
BUILTIN_HTTPS="$(env_value AISIGNX_HTTPS_PORT)"
[[ "$BUILTIN_HTTPS" =~ ^[0-9]{1,5}$ ]] && (( BUILTIN_HTTPS >= 1 && BUILTIN_HTTPS <= 65535 )) || BUILTIN_HTTPS=0
chown -R "$SERVICE_USER" "$DATA" 2>/dev/null || true
[[ "$OS" == "Linux" ]] && chgrp "$SERVICE_USER" "$ENV_FILE" 2>/dev/null || true
chmod -R go-rwx "$DATA/instance"   # the database and the secret key

run_as_service() {
  if [[ "$OS" == "Linux" ]]; then runuser -u "$SERVICE_USER" -- env "$@" 2>/dev/null || su -s /bin/sh "$SERVICE_USER" -c "env $*"
  else sudo -u "$SERVICE_USER" env "$@"; fi
}
step "Database"
( set -a; . "$ENV_FILE"; set +a; cd "$APP" && run_as_service AISIGNX_INSTANCE_DIR="$AISIGNX_INSTANCE_DIR" AISIGNX_UPLOAD_DIR="$AISIGNX_UPLOAD_DIR" \
    AISIGNX_BACKUP_DIR="$AISIGNX_BACKUP_DIR" AISIGNX_LOG_DIR="$AISIGNX_LOG_DIR" "$VENV/bin/flask" --app wsgi db upgrade 2>&1 | tail -3 | sed 's/^/    /' )
ok "Database is up to date"

# --- The setup link -----------------------------------------------------------------------
# Until an admin exists the wizard answers only on this computer (http://localhost:<port>/setup/) or to a one-time link.
# setup-link.sh makes that link for the installed server: owned by root, it reads only AISIGNX_* lines from the
# settings file and runs flask as the service user with a clean environment.
step "Setup link script $SETUP_LINK"
{
  echo '#!/usr/bin/env bash'
  echo '# Makes a new one-time link to the AiSignX setup wizard (valid 24 hours, until the admin account exists).'
  echo '# The previous link stops working. Written by install-server.sh; an upgrade rewrites it. Run it as root:'
  echo "#   sudo $SETUP_LINK            (options go to flask setup url, for example: --host signs.example.lan)"
  printf 'APP=%q\nVENV=%q\nENV_FILE=%q\nSERVICE_USER=%q\nPORT=%q\nNGINX_CONF=%q\n' "$APP" "$VENV" "$ENV_FILE" "$SERVICE_USER" "$PORT" "$NGINX_CONF"
  cat <<'EOF'
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "Run it as root: sudo $0" >&2; exit 1; }
# Only AiSignX settings (AISIGNX_*): nothing in the settings file may change how Python starts.
vars=(PATH=/usr/local/bin:/usr/bin:/bin LANG=C.UTF-8)
while IFS= read -r line || [[ -n "$line" ]]; do
  [[ "$line" =~ ^[[:space:]]*(AISIGNX_[A-Z0-9_]+)[[:space:]]*=(.*)$ ]] || continue
  name="${BASH_REMATCH[1]}"; value="${BASH_REMATCH[2]}"
  value="${value#"${value%%[![:space:]]*}"}"; value="${value%"${value##*[![:space:]]}"}"
  [[ "$value" == \"*\" ]] && value="${value:1:${#value}-2}"
  vars+=("$name=$value")
done < "$ENV_FILE"
# With nginx in front (setup-nginx.sh) the links use HTTPS on nginx's port; with built-in HTTPS (AISIGNX_HTTPS_PORT)
# and restricted plain HTTP, HTTPS on that port.
link=(--port "$PORT")
builtin=""; lan_http=""
for v in "${vars[@]}"; do
  case "$v" in AISIGNX_HTTPS_PORT=*) builtin="${v#*=}" ;; AISIGNX_LAN_HTTP=*) lan_http="${v#*=}" ;; esac
done
if [[ "$builtin" =~ ^[0-9]{1,5}$ ]] && (( builtin > 0 )) && [[ "${lan_http,,}" != "full" ]]; then
  link=(--https --port "$builtin")
fi
if [[ -f "$NGINX_CONF" ]]; then
  https_port="$(sed -nE 's/^[[:space:]]*listen[[:space:]]+([0-9]{1,5})[[:space:]]+ssl([[:space:];].*)?$/\1/p' "$NGINX_CONF" | head -n 1)"
  [[ -n "$https_port" ]] && link=(--https --port "$https_port")
fi
if command -v runuser >/dev/null 2>&1; then as=(runuser -u "$SERVICE_USER" --); else as=(sudo -u "$SERVICE_USER"); fi
cd "$APP"
exec "${as[@]}" env -i "${vars[@]}" "$VENV/bin/flask" --app wsgi setup url "${link[@]}" "$@"
EOF
} > "$SETUP_LINK.new"
chown root "$SETUP_LINK.new"; chmod 0755 "$SETUP_LINK.new"; mv -f "$SETUP_LINK.new" "$SETUP_LINK"
ok "Written"

# --- The service --------------------------------------------------------------------------
step "Starting with the system"
if [[ "$OS" == "Linux" ]]; then
  cat > "$UNIT" <<EOF
[Unit]
Description=AiSignX digital signage server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$SERVICE_USER
WorkingDirectory=$APP
EnvironmentFile=$ENV_FILE
ExecStartPre=$VENV/bin/flask --app wsgi db upgrade
ExecStart=$VENV/bin/flask --app wsgi serve --host $HOST --port $PORT
Restart=on-failure
RestartSec=5
# A little hardening: the service can only write to its own data folder.
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ProtectHome=true
ReadWritePaths=$DATA

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable aisignx >/dev/null 2>&1
  [[ $START -eq 1 ]] && systemctl restart aisignx
else
  cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>UserName</key><string>$SERVICE_USER</string>
  <key>WorkingDirectory</key><string>$APP</string>
  <key>ProgramArguments</key><array>
    <string>/bin/sh</string><string>-c</string>
    <string>set -a; . "$ENV_FILE"; set +a; export PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin; "$VENV/bin/flask" --app wsgi db upgrade; exec "$VENV/bin/flask" --app wsgi serve --host $HOST --port $PORT</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>$LOG_DIR/service.out.log</string>
  <key>StandardErrorPath</key><string>$LOG_DIR/service.err.log</string>
</dict></plist>
EOF
  chown root:wheel "$PLIST"; chmod 0644 "$PLIST"
  if [[ $START -eq 1 ]]; then launchctl bootstrap system "$PLIST" 2>/dev/null || launchctl load -w "$PLIST"; fi
fi

FW_PORTS=("$PORT"); (( BUILTIN_HTTPS > 0 )) && FW_PORTS+=("$BUILTIN_HTTPS")
if [[ $OPEN_FIREWALL -eq 1 && "$OS" == "Linux" ]]; then
  for p in "${FW_PORTS[@]}"; do
    if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then ufw allow "$p/tcp" >/dev/null && ok "Opened port $p in ufw"
    elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then firewall-cmd --permanent --add-port="$p/tcp" >/dev/null && firewall-cmd --reload >/dev/null && ok "Opened port $p in firewalld"; fi
  done
fi

if [[ $START -eq 1 ]]; then
  printf '    waiting for the server'
  for _ in $(seq 1 60); do
    if curl -fsS -o /dev/null "http://127.0.0.1:$PORT/login" 2>/dev/null || curl -sS -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/" 2>/dev/null | grep -qE '^(200|302|503)$'; then UPOK=1; break; fi
    printf '.'; sleep 1
  done; echo
  [[ "${UPOK:-0}" -eq 1 ]] || { warn "The server did not answer within a minute. Look at: $([[ "$OS" == "Linux" ]] && echo "journalctl -u aisignx -n 50" || echo "$LOG_DIR/service.err.log")"; exit 1; }
fi

step "Done"
ok "AiSignX is installed and will start with this computer."
echo "    Settings: $ENV_FILE    Data: $DATA"
echo "    $([[ "$OS" == "Linux" ]] && echo "Status: systemctl status aisignx   Logs: journalctl -u aisignx -f" || echo "Logs: $LOG_DIR/service.err.log")"
if (( BUILTIN_HTTPS > 0 )) && [[ $HTTPS -ne 1 ]]; then
  # The address of the interface with the default route (not a Docker or VM bridge).
  ip_addr="$(ip -4 route get 1.1.1.1 2>/dev/null | sed -nE 's/.* src ([0-9.]+).*/\1/p' | head -n 1)"
  [[ -n "$ip_addr" ]] || ip_addr="$(hostname -I 2>/dev/null | awk '{print $1}')"
  ok "Open https://${ip_addr:-this-computer}$([[ $BUILTIN_HTTPS != 443 ]] && echo ":$BUILTIN_HTTPS")/ (HTTPS, certificate from this server's own certificate authority)."
  if [[ -f "$DATA/tls/ca.crt" ]]; then
    fp="$("$VENV/bin/python" -I -c 'import sys
from cryptography import x509
from cryptography.hazmat.primitives import hashes
h = x509.load_pem_x509_certificate(open(sys.argv[1], "rb").read()).fingerprint(hashes.SHA256()).hex().upper()
print(":".join(h[i:i + 2] for i in range(0, len(h), 2)))' "$DATA/tls/ca.crt" 2>/dev/null || true)"
    [[ -n "$fp" ]] && echo "    CA SHA-256 fingerprint: $fp"
  else
    echo "    The CA fingerprint is on Admin > System > HTTPS once the server has started."
  fi
  echo "    Browsers warn until this PC or phone trusts the CA: System > HTTPS has the file and one-line commands."
  echo "    Other devices get only the install link, downloads, /ca.crt and /healthz over http://<this computer>:$PORT."
fi
if [[ "$HTTPS" == 1 ]]; then
  step "HTTPS with nginx"
  AISIGNX_PREFIX="$PREFIX" AISIGNX_DATA="$DATA" AISIGNX_USER="$SERVICE_USER" "$(dirname "$0")/setup-nginx.sh" --port "$PORT" \
    || warn "nginx was not set up (see above). Run scripts/setup-nginx.sh again when the problem is fixed."
else
  echo "    For HTTPS (recommended on shared networks) run scripts/setup-nginx.sh afterwards, or install again with --https."
fi

# After nginx, so the links use HTTPS when nginx is in front.
step "Finish setup"
if out="$("$SETUP_LINK" --if-needed 2>&1)"; then
  if grep -q '^Setup is already done' <<<"$out"; then
    ok "Setup is already done: sign in with the admin account."
  else
    # The CLI's own hint names bare `flask setup url`; on an installed server the right command is setup-link.sh.
    sed 's/^/    /' <<<"$out"
    ok "Finish setup in a browser on this PC at http://localhost:$PORT/setup/, or from another PC with one of the setup links above (valid for 24 hours)."
    echo "    For a new link (the old one then stops working): sudo $SETUP_LINK"
  fi
else
  printf '%s\n' "$out" | sed 's/^/    /'
  warn "Could not make the setup link. Finish setup in a browser on this PC at http://localhost:$PORT/setup/, or later run: sudo $SETUP_LINK"
fi
[[ $UPGRADE -eq 1 ]] && echo "    The previous version is kept in $APP.prev (delete it when you are happy)."
exit 0
