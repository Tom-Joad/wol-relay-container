# Pinned by digest (a multi-arch index); Dependabot proposes new digests.
FROM python:3.15-alpine@sha256:13776e2caf0d34b5e76aedb7cec8682d4912b694e2cfda15ec7391124c1d211b

# image.source is what makes the GHCR package inherit the repository's
# visibility instead of staying private on its own.
LABEL org.opencontainers.image.source="https://github.com/Tom-Joad/wol-relay-container" \
      org.opencontainers.image.title="wol-relay-container" \
      org.opencontainers.image.description="HTTP relay that sends Wake-on-LAN magic packets" \
      org.opencontainers.image.licenses="MIT"

# PUID/PGID/TZ follow the linuxserver.io parameter names. Every setting here
# can be overridden at runtime.
ENV PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    WOL_LISTEN_PORT=8099 \
    PUID=1000 \
    PGID=1000 \
    TZ=Etc/UTC

# tzdata makes TZ work (log time stamps follow it); su-exec drops privileges
# to PUID:PGID. Numeric IDs need no passwd entry, so the root filesystem can
# stay read-only. The upgrade picks up Alpine fixes newer than the pinned
# image.
RUN apk upgrade --no-cache \
 && apk add --no-cache tzdata su-exec

WORKDIR /app

# pip is only needed to install the requirements. Removing it keeps the
# libraries it bundles (urllib3, msgpack, ...) out of the image and out of
# vulnerability scans.
COPY requirements.txt ./
# The ARG reaches the RUN steps of the build only: no update ping from pip.
ARG PIP_DISABLE_PIP_VERSION_CHECK=1
RUN pip install --no-cache-dir --requirement requirements.txt \
 && pip uninstall --yes pip

COPY app.py healthcheck.py logging_setup.py wol.py ./
COPY docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh

# The container starts as root only so the entrypoint can switch to PUID:PGID
# before the relay runs. Broadcasting a UDP datagram needs no privileges, and
# the relay never runs as root.

EXPOSE 8099

# The relay is PID 1, where a signal without a handler is ignored: Python
# handles SIGINT, not SIGTERM, and Docker would kill it after 10 s.
STOPSIGNAL SIGINT

# Asks on the address and port the relay really listens on (WOL_LISTEN_HOST,
# empty settings falling back to the defaults).
HEALTHCHECK --interval=30s --timeout=5s --start-period=5s --retries=3 \
    CMD ["python", "healthcheck.py"]

ENTRYPOINT ["/usr/local/bin/docker-entrypoint.sh"]
CMD ["python", "app.py"]
