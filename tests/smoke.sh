#!/usr/bin/env bash
# Smoke test of the image, run with the same hardening as docker-compose.yml
# (read-only root, all capabilities dropped but SETUID/SETGID, no new
# privileges): settings check, the PUID/PGID drop, health, and the /wol
# endpoint sending a packet. Usage: tests/smoke.sh <image>
set -euo pipefail

IMAGE=${1:?usage: smoke.sh <image>}
NAME=wol-smoke-$$
TOKEN=smoke-test-token-$$
PUID=$(id -u); PGID=$(id -g)
[[ $PUID != 0 ]] || { PUID=1000; PGID=1000; }
HARDENING=(--read-only --cap-drop ALL --cap-add SETUID --cap-add SETGID
           --security-opt no-new-privileges)

cleanup() { docker rm -f "$NAME" >/dev/null 2>&1 || true; }
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; docker logs "$NAME" >&2 2>&1 || true; exit 1; }

# Read the whole log first: with pipefail, `docker logs | grep -q` fails at
# random when grep exits early and docker logs gets SIGPIPE.
in_log() { local out; out=$(docker logs "$NAME" 2>&1); grep -qE -- "$1" <<<"$out"; }

wait_for_exit() {
    for _ in $(seq 1 30); do
        [[ $(docker inspect -f '{{.State.Status}}' "$NAME") == running ]] || return 0
        sleep 1
    done
    return 1
}

wait_healthy() {
    for _ in $(seq 1 60); do
        [[ $(docker inspect -f '{{.State.Health.Status}}' "$NAME") == healthy ]] && return 0
        sleep 2
    done
    return 1
}

# An HTTP request from inside the container; prints the status code.
request() { # method path [token] [json body]; /api/ paths send the token as a bearer token
    docker exec -i "$NAME" python - "$@" <<'PY'
import os, sys, urllib.error, urllib.request
method, path = sys.argv[1], sys.argv[2]
token = sys.argv[3] if len(sys.argv) > 3 else ""
body = sys.argv[4].encode() if len(sys.argv) > 4 else None
req = urllib.request.Request(
    f"http://127.0.0.1:{os.environ['WOL_LISTEN_PORT']}{path}", data=body, method=method,
    headers={"Content-Type": "application/json"})
if token:
    if path.startswith("/api/"):
        req.add_header("Authorization", f"Bearer {token}")
    else:
        req.add_header("X-Auth-Token", token)
try:
    print(urllib.request.urlopen(req, timeout=5).status)
except urllib.error.HTTPError as exc:
    print(exc.code)
PY
}

echo "== without WOL_AUTH_TOKEN the container stops"
docker run -d --name "$NAME" "${HARDENING[@]}" "$IMAGE" >/dev/null
wait_for_exit || fail "kept running without WOL_AUTH_TOKEN"
in_log 'WOL_AUTH_TOKEN is required' || fail "no message about WOL_AUTH_TOKEN"
docker rm -f "$NAME" >/dev/null

echo "== a bad WOL_LOG_LEVEL stops the container with config_invalid"
docker run -d --name "$NAME" "${HARDENING[@]}" -e WOL_AUTH_TOKEN="$TOKEN" -e WOL_LOG_LEVEL=LOUD "$IMAGE" >/dev/null
wait_for_exit || fail "kept running with WOL_LOG_LEVEL=LOUD"
in_log '"event":"config_invalid".*WOL_LOG_LEVEL' || fail "no config_invalid line about WOL_LOG_LEVEL"
docker rm -f "$NAME" >/dev/null

echo "== a bad WOL_AUTH_TOKEN stops the container with config_invalid"
for bad in "x" "$TOKEN " "töken-0123456789abc"; do
    docker run -d --name "$NAME" "${HARDENING[@]}" -e WOL_AUTH_TOKEN="$bad" "$IMAGE" >/dev/null
    wait_for_exit || fail "kept running with WOL_AUTH_TOKEN='$bad'"
    in_log '"event":"config_invalid".*WOL_AUTH_TOKEN' || fail "no config_invalid line for WOL_AUTH_TOKEN='$bad'"
    docker rm -f "$NAME" >/dev/null
done

echo "== a bad WOL_LISTEN_HOST stops the container with config_invalid"
docker run -d --name "$NAME" "${HARDENING[@]}" -e WOL_AUTH_TOKEN="$TOKEN" -e WOL_LISTEN_HOST=192.168.1.300 "$IMAGE" >/dev/null
wait_for_exit || fail "kept running with WOL_LISTEN_HOST=192.168.1.300"
in_log '"event":"config_invalid".*WOL_LISTEN_HOST' || fail "no config_invalid line about WOL_LISTEN_HOST"
if in_log Traceback; then fail "a traceback instead of config_invalid"; fi
docker rm -f "$NAME" >/dev/null

echo "== the health check follows WOL_LISTEN_HOST and survives empty settings and a proxy"
# 127.0.0.2: a specific address nothing answers on at 127.0.0.1. Empty values
# fall back to the defaults, and the health check must do the same.
# A proxy in the environment must not take the check away from the relay,
# and "starting" comes first whatever the log level.
for settings in "WOL_LISTEN_HOST=127.0.0.2" "WOL_LISTEN_HOST=" "WOL_LISTEN_PORT=" \
                "WOL_LISTEN_PORT=8123 http_proxy=http://127.0.0.1:9 WOL_LOG_LEVEL=WARNING"; do
    read -ra vars <<<"$settings"
    docker run -d --name "$NAME" "${HARDENING[@]}" -e WOL_AUTH_TOKEN="$TOKEN" \
        "${vars[@]/#/--env=}" "$IMAGE" >/dev/null
    wait_healthy || fail "not healthy with $settings"
    in_log '"event":"starting"' || fail "no starting line with $settings"
    docker rm -f "$NAME" >/dev/null
done

# The entrypoint checks, as root and with the image's own sh and su-exec
# (the pytest versions of these need root, so CI runs them here): 0 and the
# zero-padded spellings, IDs su-exec would cut to 32 bits (4294967296 is
# root), (uid_t)-1, and non-numeric values.
for ids in "PUID=0" "PUID=00" "PGID=000" "PUID=4294967296" "PGID=4294967296" \
           "PUID=4294967295" "PUID=99999999999999999999" "PUID=abc" "PGID=1 0"; do
    echo "== $ids is refused"
    if out=$(docker run --rm "${HARDENING[@]}" -e "$ids" "$IMAGE" id -u 2>&1); then
        fail "started with $ids: $out"
    fi
    grep -qE 'refusing to run the relay as root|must be numeric' <<<"$out" || fail "no message about $ids: $out"
done

echo "== the entrypoint drops to PUID:PGID, leading zeros and the largest ID included"
for ids in "4242 4343 4242:4343" "004242 0004343 4242:4343" "4294967294 4294967294 4294967294:4294967294"; do
    read -r uid gid want <<<"$ids"
    got=$(docker run --rm "${HARDENING[@]}" -e PUID="$uid" -e PGID="$gid" "$IMAGE" \
        sh -c 'echo "$(id -u):$(id -g)"')
    [[ $got == "$want" ]] || fail "PUID=$uid PGID=$gid ran as $got, not $want"
done

echo "== --user without a group stops with a message that names the fix"
docker run -d --name "$NAME" "${HARDENING[@]}" --user 1000 -e WOL_AUTH_TOKEN="$TOKEN" "$IMAGE" >/dev/null
wait_for_exit || fail "kept running with group 0"
in_log '"event":"config_invalid".*--user 1000:1000' || fail "no hint to name a group"
docker rm -f "$NAME" >/dev/null

echo "== start"
docker run -d --name "$NAME" "${HARDENING[@]}" -e PUID="$PUID" -e PGID="$PGID" \
    -e WOL_AUTH_TOKEN="$TOKEN" "$IMAGE" >/dev/null
wait_healthy || fail "not healthy"
in_log '"event":"starting","version":"[0-9]+\.[0-9]+\.[0-9]+"' || fail "no starting line with the version"

USERS=$(docker exec "$NAME" ps -o user,args | awk '/app.py/ && !/awk/ {print $1}')
[[ -n $USERS ]] || fail "relay not running"
[[ $USERS != root && $USERS != 0 ]] || fail "relay runs as root"
[[ $USERS == "$PUID" || $(docker exec "$NAME" id -u "$USERS" 2>/dev/null) == "$PUID" ]] \
    || fail "relay doesn't run as PUID ($USERS)"

echo "== endpoints"
[[ $(request GET /health) == 200 ]] || fail "/health doesn't answer 200"
[[ $(request POST /wol) == 401 ]] || fail "/wol without token isn't 401"
[[ $(request POST /wol "$TOKEN" '{"mac":"not-a-mac"}') == 400 ]] || fail "invalid MAC isn't 400"
[[ $(request POST /wol "$TOKEN" '{"mac":"00:11:22:33:44:55"}') == 200 ]] || fail "valid request isn't 200"
in_log '"event":"packet_sent"' || fail "no packet_sent in the log"
[[ $(request POST /api/v1/wake) == 401 ]] || fail "/api/v1/wake without token isn't 401"
[[ $(request POST /api/v1/wake "$TOKEN" '{"mac":"00:11:22:33:44:55"}') == 200 ]] || fail "/api/v1/wake with a bearer token isn't 200"
[[ $(request POST /wol "$TOKEN" '{"mac":"11:22:33:44:55:66"') == 400 ]] || fail "truncated JSON isn't 400"
BIG=$(head -c 100000 /dev/zero | tr '\0' x)
[[ $(request POST /wol "" "$BIG") == 413 ]] || fail "a large body without token isn't 413"
in_log '"level":"ERROR"' && fail "an ERROR line in the log"
in_log '"event":"auth_rejected".*"client":' || fail "auth_rejected doesn't name the client"

echo "== idle connections are closed after 10 s"
# Waitress takes 100 connections; 100 idle ones without a token used to block
# every caller for two minutes. Closed after 10 s, checked every 5 s.
docker exec -i "$NAME" python - <<'PY' || fail "/health blocked by idle connections"
import os, socket, sys, time, urllib.request
port = int(os.environ["WOL_LISTEN_PORT"])
idle = [socket.create_connection(("127.0.0.1", port)) for _ in range(100)]
for sock in idle:
    sock.sendall(b"POST /wol HTTP/1.1\r\nHost: relay\r\n")
deadline = time.monotonic() + 25
while time.monotonic() < deadline:
    try:
        if urllib.request.urlopen(f"http://127.0.0.1:{port}/health", timeout=2).status == 200:
            sys.exit(0)
    except OSError:
        time.sleep(0.5)
sys.exit(1)
PY

if in_log "$TOKEN"; then fail "the token is in the log"; fi

echo "== docker stop ends the relay cleanly, not with SIGKILL after 10 s"
docker stop "$NAME" >/dev/null
[[ $(docker inspect -f '{{.State.ExitCode}}' "$NAME") == 0 ]] || fail "docker stop didn't end the relay cleanly"

echo "OK"
