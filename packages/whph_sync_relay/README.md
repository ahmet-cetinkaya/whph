# whph-sync-relay

An optional, self-hosted store-and-forward relay for WHPH sync. The sync
engine stays LAN-first and works fully without this relay (FR-070); the relay
exports for device pairs that are never online together.

The relay cannot read your data: it forwards and stores envelope frames it
cannot decrypt. It does see sync metadata (table names, row ids, member ids,
sizes, timing) — the full enumeration is in the app repo's
`.agents/changes/0002-self-hosted-sync-relay/spec.md` (FR-120).

## Docker Setup

The compose file builds the image from this repository, so you need a clone of it on the host.
Pre-built images are published to `ghcr.io/ahmet-cetinkaya/whph-sync-relay` on release tags; until a
release has published one, build it yourself as below.

1. From the repository root, build the image:
   ```sh
   docker build -f packages/whph_sync_relay/Dockerfile -t ghcr.io/ahmet-cetinkaya/whph-sync-relay:latest .
   ```
2. In `packages/whph_sync_relay`, create the static key and the group tokens next to `docker-compose.yml`.
   `docker run --rm ghcr.io/ahmet-cetinkaya/whph-sync-relay:latest --gen-key` prints `static-key: <hex>` and
   `fingerprint: <hex>`. Put the hex after `static-key: ` in `static.key` (keep the fingerprint for the
   invitation) and one token per line (`openssl rand -hex 32`) in `tokens.txt`. The container runs as uid
   10001 and the relay refuses a key file that is not mode 0600, so run
   `chmod 0600 static.key tokens.txt && sudo chown 10001 static.key tokens.txt` (in this order: after the
   change of owner, an ordinary user may no longer change the mode). A file owned by another user fails with `Permission denied` when the relay opens it.
3. Start it (add `--build` to rebuild after an update):
   ```sh
   docker compose up -d
   docker compose ps          # State should become "healthy"
   curl http://127.0.0.1:8787/health
   ```
   To use a published image instead, delete the `build:` block from the compose file.
4. Give each device the invitation `whph-relay://<host>:8787/<token>#<fingerprint>` (see below). For TLS
   from the internet use `docker-compose.proxy.yml` instead (see "Connecting through a reverse proxy").
5. Update: pull or rebuild, then `docker compose up -d`. The volume `relay-state` keeps cursors and pins.

## Setup (five minutes, no Docker, no TLS certificate)

1. Get the binary (build once with the Dart SDK that matches the repo):

   ```sh
   cd packages/whph_sync_relay
   dart pub get
   dart compile exe bin/relay.dart -o whph-sync-relay
   ```

2. Generate the static key (once; keep it — the invitation fingerprint pins
   it, and changing it invalidates every client):

   ```sh
   ./whph-sync-relay --gen-key
   ```

3. Create `tokens.txt` with one 256-bit hex token per sync group (64 hex
   chars per line, one line per group):

   ```sh
   openssl rand -hex 32 >> tokens.txt
   ```

4. Start it:

   ```sh
   ./whph-sync-relay --port 8787 --state-dir ./relay-state \
     --static-key-file /path/to/key.key --token-file tokens.txt
   ```

   (Note: `--static-key <hex>` is supported for testing only; production deployments must use `--static-key-file` with 0600 permissions or `WHPH_RELAY_STATIC_KEY` environment variable).

The relay listens on one port for the sync WebSocket at `/sync` and answers
`GET /health` with `200`. Nothing else is exposed (FR-109).

## The invitation string

For each group, share to the member devices (one per group token):

```
whph-relay://<host>:<port>/<token-hex>#<relay-fingerprint-hex>
whph-relays://<host>[:<port>]/<token-hex>#<relay-fingerprint-hex>
```

- `whph-relay://` connects over plain `ws://<host>:<port>` (LAN, VPN or a port
  forward to the relay itself).
- `whph-relays://` connects over `wss://<host>:<port>` (port 443 when none is
  given), for a relay behind a reverse proxy that terminates TLS with a
  certificate the device trusts. The proxy forwards to the relay's `/sync`.
- `<token-hex>`: one line of `tokens.txt` (secret: treat like a pairing
  code; rotate by generating a new token and sharing a fresh invitation).
- `<relay-fingerprint-hex>`: the fingerprint printed at startup (and by
  `--gen-key`). Clients pin it, so a man-in-the-middle on the relay hostname
  cannot capture the token (FR-121).

## What is stored

`<state-dir>/<token-prefix>/`:

- `log/<origin-hex>/<seq>.env` — opaque envelope frames stored once per group log,
  served above each member's cursor (excluding self-authored envelopes).
- `members.json` — member static pins and cursors per origin.
- `meta.json` — last completed session and dormancy flags (ids and counts
  only).

The directory can be wiped at any time: members re-deliver from their own
cursors on the next session; only delivery latency is affected.

## Limits and tuning

Defaults (override in `RelayConfig` when embedding): frame ≤ 8 MiB, value
≤ 2 MiB, batch ≤ 1 000 changes (same as a LAN peer), log bytes limit 1 GiB with
oldest-first eviction (each file counts as its size rounded up to whole 4 KiB
blocks, at least one), 32 members per token, dormant group marked after
30 days, storage reclaimed after 90 days.

## Operational notes

- The relay stores each pushed change once in the shared group log per origin.
  Members receive changes above their cursor; self-authored changes are skipped for
  delivery while advancing the author's cursor.
- The state directory is created owner-only (mode 0700); the relay refuses to
  start if the mode cannot be set. Member-to-key pins and cursors live in `members.json`
  there, so a restart does not let another device take over a member id.
- Each connection is closed after 15 minutes, after 128 MiB or 20 000
  envelopes pushed, and when a message exceeds the 64 KiB Noise message size.
- Log lines (stderr) carry reason categories and counts only: refusals
  (`auth-failed`, `pin-mismatch`, `member-cap`, ...), session outcomes and
  eviction counts. Tokens, keys and envelope content are never logged.
- After a group-key rotation, a member that only ever reaches the group
  through the relay needs one direct LAN session (or re-pairing) to receive
  the new epoch keys — key material never travels through the relay
  (FR-104a/FR-123 in the spec).
- The relay is honest-but-untrusted: a compromised relay can drop data while
  reporting success. The remedy is a LAN-direct session or re-pairing
  (FR-122 residual risk).
- Restart or wipe: see "What is stored".

## Connecting through a reverse proxy with TLS

The relay itself speaks plain WebSocket. There are two kinds of invitation:

- `whph-relay://<host>:<port>/<token>#<fingerprint>` becomes `ws://<host>:<port>`. Use it when the
  devices reach the relay port itself (LAN, a VPN such as WireGuard, or a router port forward).
- `whph-relays://<host>[:<port>]/<token>#<fingerprint>` becomes `wss://<host>:<port>` (port 443 when none
  is given). Use it when a reverse proxy such as Caddy or nginx terminates TLS in front of the relay. The
  device must trust the proxy's certificate (a public one, for example from Let's Encrypt). App versions
  without `whph-relays` support refuse this invitation.

TLS is an extra layer. The sync stream is still encrypted and authenticated end to end with Noise, the
device still pins the relay's key fingerprint, and the token is still sent only inside the Noise channel,
so a proxy that is compromised cannot read the data or capture the token.

The proxy forwards the WebSocket upgrade on `/sync` to the relay. With Caddy (it gets and renews the
certificate itself):

```caddyfile
relay.example.com {
  reverse_proxy relay:8787
}
```

With nginx:

```nginx
map $http_upgrade $connection_upgrade { default upgrade; '' close; }
server {
  listen 443 ssl;
  server_name relay.example.com;
  ssl_certificate     /etc/nginx/certs/relay.example.com.crt;
  ssl_certificate_key /etc/nginx/certs/relay.example.com.key;
  location / {
    proxy_pass http://relay:8787;
    proxy_http_version 1.1;
    proxy_set_header Upgrade $http_upgrade;
    proxy_set_header Connection $connection_upgrade;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_read_timeout 3600s;
    proxy_send_timeout 3600s;
  }
}
```

nginx needs the long timeouts because a session can last 15 minutes; Caddy needs nothing extra and sets
`X-Forwarded-For` by default. The invitation for both is `whph-relays://relay.example.com/<token>#<fingerprint>`.

`docker-compose.proxy.yml` is a complete example: Caddy with TLS in front of the relay, the relay port not
published, and the relay trusting only Caddy's fixed address.

### Per-address limits behind a proxy

The relay admits one handshake per 10 seconds and 4 connections per client address. By default the client
address is the TCP peer. Behind a proxy every device then has the proxy's address and shares one budget,
so a second device that connects within 10 seconds gets HTTP 429.

`--trusted-proxy` fixes this. It takes a comma-separated list of addresses or CIDR ranges:

```sh
relay ... --trusted-proxy 172.30.0.2
```

When the TCP peer is in that list, the relay reads `X-Forwarded-For` and counts the connection against the
rightmost address in it that is not itself a trusted proxy. Each proxy appends the address it received the
request from, so anything a client wrote in the header itself is to the left of that address and is never
read. When the TCP peer is not in the list, the header is ignored. Without the option the header is never
read. When the header is missing or holds something that is not an address, the proxy's address is used.
The limit of 16 connections in total still applies to all clients together.

List only your proxies. Any host in the list can claim any client address, so:

- Do not list a whole Docker network or a LAN range when other hosts can reach the relay from it. Give the
  proxy a fixed address, as `docker-compose.proxy.yml` does, and list only that address.
- Do not publish the relay port when you trust a proxy. With Docker's port mapping, outside clients can
  reach the relay from the network's gateway address, and that address must not be in the list.

Without a trusted proxy you can raise the shared limits instead:

```sh
relay ... --handshake-interval-seconds 1 --max-connections-per-source 16
```

`--handshake-interval-seconds 0` turns handshake pacing off. A value that is not a whole number in range
(for example `-1` or `abc`) stops the relay with exit code 64 instead of falling back to the default.

The per-address key of an IPv4 client is its IPv4 address. IPv6 clients share a limit per `/64` prefix.

Keep the relay port closed to the internet if you rely on a large value.

## Backup and restore

State lives in the `--state-dir` (`/data/relay-state` in the image). Back up three things:

1. The static key (`static.key` or `WHPH_RELAY_STATIC_KEY`). If it is lost, the fingerprint changes and every
   invitation and every paired device must be set up again.
2. `tokens.txt`.
3. The state directory. It is optional (devices re-deliver from their own cursors), but it keeps cursors and
   member pins, so restoring it avoids re-delivery and keeps the one-key-per-member pins. A restored old
   state directory also brings back the old pins and cursors: a device that was removed or replaced since the
   backup is pinned again, and a device that synced after the backup sends its newer changes again.

Stop the container first (`docker compose stop`), copy the state directory, start it again. To restore,
create an empty volume, copy the files in keeping owner `10001` and mode `0700` on the directory, and start
the relay with the same key and token file. This was tested: stop, copy the volume with a throwaway
container, restore into a new volume, start a new container, then run the end-to-end suite against it.

`docker stop` is clean: the relay handles SIGTERM and exits at once.

## Health check and logs

The image has a `HEALTHCHECK` (`relay --healthcheck`, a request to `/health` on the container's own port).
It takes no flags, so it probes port 8787 unless the environment variable `WHPH_RELAY_PORT` is set. If the
relay listens on another port, set `WHPH_RELAY_PORT` for the container (the relay reads it as the default for
`--port`); otherwise `docker ps` shows `unhealthy` although the relay works.
`docker ps` shows `healthy` or `unhealthy`. `docker logs <name>` shows reason categories and counts only
(`refused reason=auth-failed`, `session-complete envelopes-in=N`); tokens, keys and envelope contents are
never logged.

## Troubleshooting

- **Exit 77, permission error:** the static key file must be mode `0600` and readable by uid 10001
  (`chmod 0600 static.key tokens.txt && chown 10001 static.key tokens.txt`). On a host without `sudo`, do it
  with the image: `docker run --rm --user 0 --entrypoint chown -v "$PWD:/w" <image> 10001 /w/static.key /w/tokens.txt`.
- **Exit 64, configuration error:** one 64-character lowercase hex token per line, and a 64-character key.
- **HTTP 429 for a second device:** see the per-address limits above.
- **Token changes:** the relay reads `tokens.txt` at start, so restart it after an edit.
- **Disk:** each group log is capped at 1 GiB, oldest first; devices that fell behind see a gap and sync
  over LAN. Each token is one group, and a removed token's group stays until it is reclaimed after 90
  idle days, so size the volume as disk ≈ (tokens + tokens removed in the last 90 days) × 1 GiB (lower
  `logBytesLimit` when embedding to need less). Deleting a removed token's group directory frees its space
  at once. A full group holds up to about 262 000 small files, one inode each: check that the volume has
  enough inodes (on ext4, `mkfs.ext4 -i 4096` gives one per 4 KiB).
- **Read-only root file system** works if `/data/relay-state` is a writable volume.
