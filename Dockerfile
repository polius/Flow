# Flow — single container, single port.
#
# Base images are pinned by digest (tag kept alongside for readability);
# Dependabot bumps both, and CI builds and smoke-tests the result.

# ---- Stage 1: frontend build ------------------------------------------------
# The output is static files, so this stage always runs on the build host's
# own platform — no emulation for the arm64 image.
FROM --platform=$BUILDPLATFORM node:26-alpine@sha256:454d0b047f8c94058fee4e5c4c05c6ff84eb61989321c334cbb6f343f295a9eb AS frontend
WORKDIR /build
COPY frontend/package.json frontend/package-lock.json ./
RUN npm ci
COPY frontend/ ./
RUN npm run build

# ---- Stage 2: python dependencies -------------------------------------------
FROM python:3.15-alpine@sha256:0f9552bb28711333da16915ec146f5e6bb44a7fdac9ced15dc17c2e0206346dd AS backend
RUN python -m venv /opt/venv
ENV PATH="/opt/venv/bin:$PATH"
# requirements.txt is the hashed lock compiled from requirements.in, so
# every transitive dependency is pinned and verified.
COPY backend/requirements.txt ./
# No compiler in the image: pydantic-core publishes musllinux wheels, and
# watchdog's sdist builds pure Python on Linux (its C extension is macOS's
# FSEvents only).
# Bytecode is compiled once here: at runtime /opt/venv is read-only to the
# app user, so anything not precompiled is recompiled on every boot.
RUN set -eux; \
    pip install --no-cache-dir --require-hashes -r requirements.txt; \
    pip uninstall -y pip; \
    find /opt/venv -type d \( -name "__pycache__" -o -name "tests" \) -prune -exec rm -rf {} +; \
    python -m compileall -q -j 0 --invalidation-mode checked-hash /opt/venv/lib

# ---- Stage 3: runtime --------------------------------------------------------
FROM python:3.15-alpine@sha256:0f9552bb28711333da16915ec146f5e6bb44a7fdac9ced15dc17c2e0206346dd AS runtime
# tini: PID 1 signal handling. bash: the start script uses `wait -n`
# and pipefail — kept on real bash for predictability, not busybox ash.
# ffmpeg: scan-time loudness analysis; its absence degrades gracefully —
# tracks just play at unity gain.
# su-exec: start.sh runs as root just long enough to prepare a root-owned
# bind mount, then re-execs the servers as the unprivileged app user.
# apk upgrade: the pinned base image only carries the Alpine packages from
# the day it was built, and Dependabot can't see them. Upgrading here picks
# up security fixes without waiting for an upstream rebuild — but only when
# this layer actually re-runs, which is why the release build skips the cache
# for the runtime stage (see release.yml).
RUN apk upgrade --no-cache \
 && apk add --no-cache nginx tini bash ffmpeg su-exec \
 && addgroup -g 1000 flow \
 && adduser -D -u 1000 -G flow flow

WORKDIR /app
COPY --from=backend /opt/venv /opt/venv
COPY --from=frontend /build/dist /app/static
COPY backend/app /app/app
COPY nginx/default.conf nginx/headers-common.conf nginx/security-headers.conf nginx/proxy-api.conf /app/nginx/
COPY docker/start.sh /app/start.sh

# /app stays root-owned and read-only to the app user: a parser exploit
# can't rewrite the code or the nginx config. Only /flow and nginx's temp
# dir are writable. The app's bytecode is compiled here for the same
# reason as the venv's.
RUN --mount=type=bind,source=docker/csp-hashes.py,target=/tmp/csp-hashes.py \
    set -eux; \
    python /tmp/csp-hashes.py /app/static/index.html /app/nginx/security-headers.conf; \
    python -m compileall -q -j 0 --invalidation-mode checked-hash /app/app; \
    chmod 0755 /app/start.sh; \
    mkdir -p /flow/music /flow/data /tmp/nginx; \
    chown flow:flow /flow /flow/music /flow/data /tmp/nginx

# No USER directive: the container starts as root so start.sh can prepare
# a bind-mounted /flow whose host directory is root-owned (NAS shares
# usually are). A bind mount shadows the /flow dirs created above, and a
# plain non-root container can't mkdir inside such a mount. Once the
# writable dirs are in place, start.sh drops to PUID:PGID (default
# flow:flow, 1000:1000) — nginx and uvicorn never run as root. An explicit
# `docker run --user …` skips all of this and runs directly as that user.
ENV PATH="/opt/venv/bin:$PATH" \
    FLOW_MUSIC_DIR=/flow/music \
    FLOW_DATA_DIR=/flow/data \
    FLOW_DIST_DIR=/app/static \
    FLOW_STREAM_MODE=nginx

EXPOSE 8080

HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
    CMD python -c "import urllib.request,sys; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:8080/api/health', timeout=4).status == 200 else 1)"

ENTRYPOINT ["/sbin/tini", "--"]
CMD ["/app/start.sh"]
