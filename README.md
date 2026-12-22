# wol-relay-container

[![Build and push image](https://github.com/Tom-Joad/wol-relay-container/actions/workflows/build-and-push.yml/badge.svg)](https://github.com/Tom-Joad/wol-relay-container/actions/workflows/build-and-push.yml)

A small HTTP relay that sends a Wake-on-LAN magic packet when it receives an
authenticated request. Built as a trigger target for Home Assistant, but it is
plain HTTP and works with anything that can issue a `POST`.

| Architecture | Available |
| :----: | :----: |
| amd64 | ✅ |
| arm64 | ✅ |

| Tag | Description |
| :----: | --- |
| `1.2.3` | A specific release |
| `1.2` | Latest patch of a minor version |
| `latest` | Latest release |
| `sha-<commit>` | The build of one commit |

The container runs with `network_mode: host` on a Docker host that sits in the
same layer 2 segment as the machine to be woken, so the UDP broadcast reaches
the target without macvlan or bridge gymnastics.

Everything environment-specific (the shared secret, the target MAC, the
broadcast address, the ports) is supplied through environment variables at
runtime. The repository contains no real values.

## Endpoints

| Method | Path            | Auth                    | Purpose             |
| ------ | --------------- | ----------------------- | ------------------- |
| `POST` | `/api/v1/wake`  | `Authorization: Bearer` | Send a magic packet |
| `POST` | `/wol`          | `X-Auth-Token`          | Send a magic packet |
| `GET`  | `/health`       | none                    | Liveness probe      |

`/api/v1/wake` and `/wol` do the same and take the same token
(`WOL_AUTH_TOKEN`); each path accepts only its own header. `/wol` stays for
existing callers; new callers should use `/api/v1/wake`. A caller can move
from one to the other at any time without any change on the relay.

Both accept an optional JSON body. Without one, the magic packet goes
to `WOL_TARGET_MAC`:

```json
{ "mac": "aa:bb:cc:dd:ee:ff" }
```

The `mac` field (and `WOL_TARGET_MAC`) accepts `aa:bb:cc:dd:ee:ff`,
`AA-BB-CC-DD-EE-FF`, `aabb.ccdd.eeff` and `aabbccddeeff`, in upper or lower
case, and nothing else. Set `WOL_ALLOW_BODY_MAC=false` to refuse
per-request overrides and pin the relay to its configured target.

### Responses

| Status | Meaning                                                        |
| ------ | -------------------------------------------------------------- |
| `200`  | Packet sent; the body echoes `mac`, `broadcast` and `port`     |
| `400`  | Body that isn't a JSON object (or sent without `Content-Type: application/json`), a key given twice, invalid MAC, or no target configured/supplied |
| `401`  | Missing or wrong token (`/api/v1/wake` adds `WWW-Authenticate: Bearer`) |
| `413`  | Request body larger than 4 KiB                                  |
| `429`  | Too many wrong tokens from this client address; see `Retry-After` |
| `502`  | The datagram could not be sent (socket error)                   |

Every answer is JSON (errors as `{"error": "..."}`, also `404` and `405`)
and carries `Cache-Control: no-store`.

A `200` means the packet left the host. Wake-on-LAN is fire-and-forget: it is
not a confirmation that the target actually woke up.

## Parameters

Parameters follow the [linuxserver.io](https://docs.linuxserver.io/) style.

| Parameter                       | Function                                                          |
| ------------------------------- | ----------------------------------------------------------------- |
| `--network host`                | Required: the broadcast must reach the target's layer 2 segment    |
| `-e PUID=1000`                  | User ID the relay runs as; never `0`                               |
| `-e PGID=1000`                  | Group ID the relay runs as; never `0`                              |
| `-e TZ=Etc/UTC`                 | Time zone, e.g. `Europe/Berlin`; log time stamps follow it         |
| `-e WOL_AUTH_TOKEN=`            | Shared secret, required (see the table below)                      |
| `--read-only`                   | Supported: the relay writes no files                               |
| `--cap-drop ALL --cap-add SETUID --cap-add SETGID` | Supported: all the entrypoint needs to switch to `PUID:PGID` |

```bash
docker run -d --name wol-relay --restart unless-stopped \
  --network host --read-only \
  --cap-drop ALL --cap-add SETUID --cap-add SETGID \
  --security-opt no-new-privileges:true \
  -e PUID=1000 -e PGID=1000 -e TZ=Europe/Berlin \
  -e WOL_AUTH_TOKEN=... -e WOL_TARGET_MAC=aa:bb:cc:dd:ee:ff \
  ghcr.io/tom-joad/wol-relay-container:latest
```

The container starts as root only so the entrypoint can switch to `PUID:PGID`;
the relay itself never runs as root, and `PUID`/`PGID` of `0` abort the start.
Started with `--user`, the container runs as that user and ignores both; name
a group too (`--user 1000:1000`), or Docker picks group `0`, which aborts the
start as well. This image deliberately does not use the linuxserver.io base image (s6-overlay,
docker mods): the relay is stateless, and the small Alpine image keeps
`read_only` and a minimal set of capabilities.

## Environment variables

| Variable                | Required | Default           | Description                                                        |
| ----------------------- | -------- | ----------------- | ------------------------------------------------------------------ |
| `WOL_AUTH_TOKEN`        | yes      | —                 | Shared secret expected as the bearer token (`/api/v1/wake`) or in the `X-Auth-Token` header (`/wol`): 16 or more printable ASCII characters, no leading or trailing whitespace |
| `WOL_TARGET_MAC`        | no\*     | —                 | Default target MAC address                                          |
| `WOL_ALLOW_BODY_MAC`    | no       | `true`            | Allow `{"mac": "..."}` in the request body to override the target   |
| `WOL_BROADCAST_ADDRESS` | no       | `255.255.255.255` | Broadcast destination; a subnet broadcast also works                |
| `WOL_PORT`              | no       | `9`               | UDP port the magic packet is sent to (typically 9 or 7)             |
| `WOL_LISTEN_HOST`       | no       | `0.0.0.0`         | HTTP bind address: an IP address or `localhost`; empty means the default |
| `WOL_LISTEN_PORT`       | no       | `8099`            | HTTP bind port                                                      |
| `WOL_LOG_LEVEL`         | no       | `INFO`            | `DEBUG`, `INFO`, `WARNING` or `ERROR`                               |

\* Either `WOL_TARGET_MAC` must be set or `WOL_ALLOW_BODY_MAC` must stay
enabled; otherwise the relay has no way to learn a target and refuses to
start. An invalid value in any variable (a token that is too short or has
whitespace or non-ASCII characters around or in it, a `WOL_LISTEN_HOST` that
isn't an IP address) also aborts startup with a logged reason rather than
failing on the first request; so does a listen address or port that is
already taken (`listen_failed`). The container's health check asks on the
address and port the relay listens on.

## Deployment

```bash
cp .env.example .env
```

Fill in `.env`, at minimum `WOL_AUTH_TOKEN` and `WOL_TARGET_MAC`. Generate a
token with:

```bash
openssl rand -hex 32
```

Then start the prebuilt image (`ghcr.io/tom-joad/wol-relay-container:latest`,
see [docker-compose.yml](docker-compose.yml)):

```bash
docker compose up -d
```

To build the image yourself instead, replace the `image:` line in
`docker-compose.yml` with `build: .` and run `docker compose up -d --build`.

`network_mode: host` is a Linux-only Docker feature. On Docker Desktop for
macOS or Windows the container does not share the host's layer 2 segment and
the broadcast will not reach the target.

### Prebuilt image

`docker compose up -d` pulls it; to fetch it by hand:

```bash
docker pull ghcr.io/tom-joad/wol-relay-container:latest
```

Each release (a `v*` tag) builds and publishes `linux/amd64` and
`linux/arm64` images to `ghcr.io/tom-joad/wol-relay-container`, tagged with
the version (e.g. `1.2.3`), the minor version (`1.2`), `latest` and
`sha-<commit>`. Pushes to `main` only run the tests. Images carry
a build provenance attestation and an SBOM, and are signed keylessly with
cosign:

```bash
cosign verify ghcr.io/tom-joad/wol-relay-container:latest \
  --certificate-identity-regexp "^https://github.com/Tom-Joad/wol-relay-container/" \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
```

The pipeline first runs the test suite, a `pip-audit` dependency check and a
gitleaks secret scan; nothing reaches the registry unless all three pass. The
built image is then scanned with Trivy, in report-only mode so a fresh
base-image CVE cannot block a fix from shipping.

## Example request

```bash
curl -sS -X POST http://HOST_ADDRESS:8099/api/v1/wake \
  -H "Authorization: Bearer $WOL_AUTH_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"mac": "aa:bb:cc:dd:ee:ff"}'
```

Using the configured default target instead:

```bash
curl -sS -X POST http://HOST_ADDRESS:8099/api/v1/wake -H "Authorization: Bearer $WOL_AUTH_TOKEN"
```

The same with the older form:

```bash
curl -sS -X POST http://HOST_ADDRESS:8099/wol -H "X-Auth-Token: $WOL_AUTH_TOKEN"
```

## Home Assistant

Put the secret in `secrets.yaml` rather than in `configuration.yaml`:

```yaml
# secrets.yaml
wol_relay_url: "http://HOST_ADDRESS:8099/api/v1/wake"
wol_relay_auth: "Bearer YOUR_SHARED_SECRET"
```

```yaml
# configuration.yaml
rest_command:
  wake_target:
    url: !secret wol_relay_url
    method: POST
    headers:
      Authorization: !secret wol_relay_auth
      Content-Type: application/json
    payload: '{"mac": "AA:BB:CC:DD:EE:FF"}'
```

A `rest_command` that still sends `X-Auth-Token` to `/wol` keeps working;
to move it, change the URL and the header together. Omit `payload` to fall
back to `WOL_TARGET_MAC`. The command then becomes
available as the `rest_command.wake_target` action in automations and scripts.

## Upgrading from 1.x

2.0.0 is stricter than 1.x. Check these before or right after the update:

- A token shorter than 16 characters, or one with whitespace around it,
  stops the container with `config_invalid` (rules under
  [Environment variables](#environment-variables)). Replace it
  (`openssl rand -hex 32`) in the relay and in every caller.
- A request with a body needs `Content-Type: application/json`; 1.x ignored
  a body without it and woke the default target, 2.0.0 answers `400`. In
  Home Assistant, give every `rest_command` with a `payload` that header,
  as in the example above. A request without a body still wakes
  `WOL_TARGET_MAC`.
- A caller with an old token is locked out with `429` after 20 tries (see
  [Security notes](#security-notes)): fix its token, then wait up to 15
  minutes or restart the relay.
- `PUID` or `PGID` written with zeros only (`00`) is refused like `0`.

## Unraid

A template is in [unraid/](unraid/): see [README-UNRAID.md](unraid/README-UNRAID.md).

## Logging

One JSON object per line on stdout, so `docker logs` stays greppable and
machine-readable. Time stamps are local time with a UTC offset according to
`TZ` (`Z` for UTC). The auth token is never logged, neither on success nor on
rejection.

```json
{"ts":"2026-01-01T13:00:00.000+01:00","level":"INFO","event":"packet_sent","mac":"aa:bb:cc:dd:ee:ff","broadcast":"255.255.255.255","port":9,"bytes":102,"source":"env"}
{"ts":"2026-01-01T13:00:05.000+01:00","level":"WARNING","event":"auth_rejected","path":"/wol","client":"192.168.1.20"}
```

## Security notes

- The relay speaks plain HTTP. Keep it on a trusted network segment, or put a
  TLS-terminating reverse proxy in front of it.
- The token is compared in constant time. Wrong tokens are counted per client
  address (IPv6: per /64 network): 20 in 15 minutes lock that address out with
  `429` (and a `Retry-After` header, also for a correct token) until the oldest
  failure leaves the window. The count is kept in memory, so a restart clears
  it.
  Behind a reverse proxy every request comes from the proxy's address, so
  the limit then applies to all callers together. The limit slows guessing
  down but doesn't replace a long random secret.
- A connection is closed after 10 s without data and after 20 s in any case,
  so slow clients can't hold all connections for good.
- A request body is limited to 4 KiB; anything bigger gets `413` before it is
  read. The `auth_rejected` log line names the client address; the lock-out
  is logged once per address and window (`auth_throttled`).
- Anyone holding the token can wake any MAC address reachable from the host
  unless `WOL_ALLOW_BODY_MAC=false` pins the target.

## Development

```bash
python -m venv .venv && . .venv/bin/activate
pip install -r requirements-dev.txt
pytest
```

A smoke test checks the built image with the same hardening as
`docker-compose.yml` (read-only, capabilities dropped):

```bash
docker build -t wol-relay:dev .
tests/smoke.sh wol-relay:dev
```

Run it locally without Docker:

```bash
WOL_AUTH_TOKEN=$(openssl rand -hex 32) WOL_TARGET_MAC=aa:bb:cc:dd:ee:ff python app.py
```

## Contributing and security

Changes are listed in [CHANGELOG.md](CHANGELOG.md). Report vulnerabilities
privately, see [SECURITY.md](SECURITY.md).

## License

MIT, see [LICENSE](LICENSE).
