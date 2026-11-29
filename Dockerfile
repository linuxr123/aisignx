# AiSignX v3 server image.
#   docker build -t aisignx .
#   docker run -d -p 8443:8443 -p 5000:5000 -e AISIGNX_TLS_NAMES=<host LAN IP> -v aisignx-data:/data aisignx
# HTTPS on 8443 with this install's own certificate authority (kept in /data/tls), and restricted
# plain HTTP on 5000 (install links, checksum-checked downloads, /ca.crt, /healthz; the rest redirects).
# All data (database, secret key, uploads, backups, logs, TLS files) lives in the /data volume.
# There are no default credentials. Until an admin exists, the setup wizard opens only with the
# one-time link the container prints at start (docker logs <container>).
# See docs/docker.md.
FROM python:3.12-slim

# ffmpeg: video length and thumbnails. chromium: web page previews.
# fonts-dejavu-core: text on title cards and web previews. tini: signal handling as PID 1.
RUN apt-get update \
    && apt-get install -y --no-install-recommends ffmpeg chromium fonts-dejavu-core tini \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app

# requirements.txt is a hashed lock (compiled from requirements.in by tools/lock-deps.ps1).
COPY server/requirements.txt /app/requirements.txt
RUN pip install --no-cache-dir -r /app/requirements.txt --require-hashes

COPY server/ /app/
COPY docker/entrypoint.sh /app/docker/entrypoint.sh
# Strip CR in case the file was checked out with Windows line endings.
RUN sed -i 's/\r$//' /app/docker/entrypoint.sh && chmod 0755 /app/docker/entrypoint.sh

# Run as a non-root user (uid 1000) that owns /data. Bind mounts must be writable by uid 1000.
RUN useradd --uid 1000 --user-group --create-home --shell /usr/sbin/nologin aisignx \
    && mkdir -p /data \
    && chown aisignx:aisignx /data

ENV AISIGNX_INSTANCE_DIR=/data/instance \
    AISIGNX_UPLOAD_DIR=/data/uploads \
    AISIGNX_BACKUP_DIR=/data/backups \
    AISIGNX_LOG_DIR=/data/logs \
    AISIGNX_TLS_DIR=/data/tls \
    AISIGNX_HTTP_PORT=5000 \
    AISIGNX_HTTPS_PORT=8443 \
    AISIGNX_BROWSER=/usr/bin/chromium \
    AISIGNX_BROWSER_NO_SANDBOX=1 \
    PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1

USER aisignx
VOLUME /data
EXPOSE 5000 8443

HEALTHCHECK --interval=30s --timeout=10s --start-period=60s --retries=3 \
    CMD python -c "import urllib.request,sys; urllib.request.urlopen('http://127.0.0.1:5000/healthz', timeout=5)" || exit 1

ENTRYPOINT ["tini", "--", "/app/docker/entrypoint.sh"]
