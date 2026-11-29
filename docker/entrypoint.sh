#!/bin/sh
# AiSignX container start: create the data folders, then run the same start as the Windows and Linux
# service (python -m aisignx.service_entry): database migrations, this install's own certificate
# authority and HTTPS certificate in $AISIGNX_TLS_DIR (made once, kept in the /data volume), the
# one-time setup link while no admin exists, then one cheroot process with HTTPS on $AISIGNX_HTTPS_PORT
# and restricted plain HTTP on $AISIGNX_HTTP_PORT (live updates to screens need a single process).
set -eu

# An install from before built-in HTTPS (no TLS folder yet) has screens paired over plain HTTP.
# Restricting port 5000 would cut them off, so such an install keeps serving everything on plain HTTP
# (AISIGNX_LAN_HTTP=full) until the admin sets AISIGNX_LAN_HTTP=restricted or deletes the marker.
# An existing install is found by its SQLite database, its secret key (also there when the database is
# Postgres, AISIGNX_DATABASE_URL), any uploaded file, or (a database other than SQLite and a secret key
# from the environment) any file in the backups or logs folder.
MARKER="$AISIGNX_INSTANCE_DIR/lan-http-full"
has_files() {
    [ -d "$1" ] && [ -n "$(find "$1" -type f 2>/dev/null | head -n 1)" ]
}
existing=""
db_url="${AISIGNX_DATABASE_URL:-}"
if [ -f "$AISIGNX_INSTANCE_DIR/aisignx.db" ] || [ -f "$AISIGNX_INSTANCE_DIR/secret_key" ]; then
    existing=1
elif has_files "$AISIGNX_UPLOAD_DIR"; then
    existing=1
elif [ -n "$db_url" ] && [ "${db_url#sqlite}" = "$db_url" ] && [ "${db_url#SQLITE}" = "$db_url" ] &&
        { has_files "$AISIGNX_BACKUP_DIR" || has_files "$AISIGNX_LOG_DIR"; }; then
    existing=1
fi
if [ -n "$existing" ] && [ ! -d "$AISIGNX_TLS_DIR" ]; then
    mkdir -p "$AISIGNX_INSTANCE_DIR" 2>/dev/null || true
    : > "$MARKER" 2>/dev/null || true
fi
if [ -z "${AISIGNX_LAN_HTTP:-}" ] && [ -f "$MARKER" ]; then
    export AISIGNX_LAN_HTTP=full
    echo "aisignx: this install had only plain HTTP, so port 5000 still serves everything (AISIGNX_LAN_HTTP=full)." >&2
    echo "aisignx: once the screens use https, set AISIGNX_LAN_HTTP=restricted or delete $MARKER." >&2
fi

for dir in "$AISIGNX_INSTANCE_DIR" "$AISIGNX_UPLOAD_DIR" "$AISIGNX_BACKUP_DIR" "$AISIGNX_LOG_DIR" "$AISIGNX_TLS_DIR"; do
    if ! mkdir -p "$dir" 2>/dev/null || [ ! -w "$dir" ]; then
        echo "aisignx: cannot write to $dir as uid $(id -u)." >&2
        echo "aisignx: for a bind mount, run on the host: sudo chown -R 1000:1000 <host folder>" >&2
        exit 1
    fi
done
# The CA key and the server key live here: only this account may look inside.
chmod 700 "$AISIGNX_TLS_DIR" 2>/dev/null || true

if [ -z "${AISIGNX_TLS_NAMES:-}" ]; then
    echo "aisignx: AISIGNX_TLS_NAMES is empty. The HTTPS certificate then names only the container. Set it to" >&2
    echo "aisignx: the address screens use to reach this host (its LAN IP or DNS name), then restart." >&2
fi

cd /app
# Until an admin exists the wizard only answers to a one-time link: the start prints it (https, a new
# one at every start, for AISIGNX_TLS_NAMES and localhost).
exec python -m aisignx.service_entry --host 0.0.0.0
