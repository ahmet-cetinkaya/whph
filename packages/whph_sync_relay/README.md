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
2. Create the static key and the group tokens **outside the clone**, in a directory only the relay can read.
   The compose files read them from `/etc/whph-relay`, or from the directory in `WHPH_RELAY_SECRETS_DIR`.
   A secret inside the clone could be committed or copied into an image by mistake (the package's `.gitignore`
   and `Dockerfile.dockerignore` list `static.key`, `tokens.txt`, `*.key` and `relay-state/` as a second guard).
   The container runs as uid 10001, and the relay refuses a key file or token file that group or others can
   read (exit 77). So the directory gets mode 0700, and the image itself writes the files with mode 0600, owned
   by uid 10001:
   ```sh
   export WHPH_RELAY_SECRETS_DIR=/etc/whph-relay     # the default; set another directory if you like
   sudo install -d -m 0700 "$WHPH_RELAY_SECRETS_DIR"
   docker run --rm --user 0 --entrypoint sh -v "${WHPH_RELAY_SECRETS_DIR:-/etc/whph-relay}:/secrets" \
     ghcr.io/ahmet-cetinkaya/whph-sync-relay:latest -c '
       set -e
       if [ -e /secrets/static.key ] || [ -e /secrets/tokens.txt ]; then
         echo "a key or token file is already there: not overwritten" >&2
         exit 1
       fi
       relay --gen-key > /tmp/key.txt
       sed -n "s/^static-key: //p" /tmp/key.txt > /secrets/static.key
       head -c 32 /dev/urandom | od -An -tx1 | tr -d " \n" > /secrets/tokens.txt
       echo >> /secrets/tokens.txt
       chown 10001 /secrets/static.key /secrets/tokens.txt
       chmod 0600 /secrets/static.key /secrets/tokens.txt
       sed -n "s/^fingerprint: //p" /tmp/key.txt'
   ```
   It prints the fingerprint: keep it for the invitation. `tokens.txt` now holds one token (one group). Add a
   token for another group with:
   ```sh
   docker run --rm --user 0 --entrypoint sh -v "${WHPH_RELAY_SECRETS_DIR:-/etc/whph-relay}:/secrets" \
     ghcr.io/ahmet-cetinkaya/whph-sync-relay:latest \
     -c 'head -c 32 /dev/urandom | od -An -tx1 | tr -d " \n" >> /secrets/tokens.txt; echo >> /secrets/tokens.txt'
   ```
   A file owned by another user fails with `Permission denied` when the relay opens it.
3. Start it (add `--build` to rebuild after an update). Keep `WHPH_RELAY_SECRETS_DIR` set if you changed it:
   ```sh
   cd packages/whph_sync_relay
   docker compose up -d
   docker compose ps          # State should become "healthy"
   curl http://127.0.0.1:8787/health
   ```
   To use a published image instead, delete the `build:` block from the compose file.
4. Give each device the invitation `whph-relay://<host>:8787/<token>#<fingerprint>` (see below). For TLS
   from the internet use `docker-compose.proxy.yml` instead (see "Connecting through a reverse proxy").
5. Update: pull or rebuild, then `docker compose up -d`. The volume `relay-state` keeps cursors and pins.

   **Coming from a setup with the secrets in the clone?** The compose files used to read `static.key` and
   `tokens.txt` from `packages/whph_sync_relay`; now they read the secrets directory. Do **not** run step 2: it
   makes a new key, which changes the fingerprint and invalidates every invitation. Move your two files instead,
   before you start the relay:
   ```sh
   cd packages/whph_sync_relay
   export WHPH_RELAY_SECRETS_DIR=/etc/whph-relay     # the default
   sudo install -d -m 0700 "$WHPH_RELAY_SECRETS_DIR"
   sudo mv -i static.key tokens.txt "$WHPH_RELAY_SECRETS_DIR"/
   sudo chown 10001 "$WHPH_RELAY_SECRETS_DIR"/static.key "$WHPH_RELAY_SECRETS_DIR"/tokens.txt
   sudo chmod 0600 "$WHPH_RELAY_SECRETS_DIR"/static.key "$WHPH_RELAY_SECRETS_DIR"/tokens.txt
   ```

## Setup (five minutes, no Docker, no TLS certificate)

1. Get the binary (build once with the Dart SDK that matches the repo):

   ```sh
   cd packages/whph_sync_relay
   dart pub get
   dart compile exe bin/relay.dart -o whph-sync-relay
   ```

2. Generate the static key and save it outside the clone (once; keep it — the invitation fingerprint pins
   it, and changing it invalidates every client). The relay prints the fingerprint when it starts:

   ```sh
   export WHPH_RELAY_HOME="$HOME/.whph-relay"
   mkdir -m 0700 -p "$WHPH_RELAY_HOME"
   (umask 077; set -C; ./whph-sync-relay --gen-key | sed -n 's/^static-key: //p' > "$WHPH_RELAY_HOME/key.key")
   ```

   `set -C` makes the command fail instead of overwriting a key that is already there.

3. Create `tokens.txt` with one 256-bit hex token per sync group (64 hex
   chars per line, one line per group):

   ```sh
   (umask 077; openssl rand -hex 32 >> "$WHPH_RELAY_HOME/tokens.txt")
   ```

4. Start it:

   ```sh
   ./whph-sync-relay --port 8787 --state-dir "$WHPH_RELAY_HOME/state" \
     --static-key-file "$WHPH_RELAY_HOME/key.key" --token-file "$WHPH_RELAY_HOME/tokens.txt"
   ```

   The key file and the token file must be mode 0600 or stricter: the relay exits with code 77 and names the
   file otherwise. The key comes from exactly one source: `--static-key-file`, or the environment variable
   `WHPH_RELAY_STATIC_KEY` as a fallback for platforms that cannot mount a secret file. Giving both stops the
   start with exit code 64, and the image passes `--static-key-file` by default: to use the variable in a
   container, override the command without that flag. The tokens still need a mode 0600 file. The start log says `static-key source=file` or `static-key source=env` and never
   the key. There is no `--static-key` flag, because a key on the command line shows in the process list.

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

`<state-dir>/.lock` is the lock of the relay process: a second relay on the same state directory exits with
code 75 and a message naming the directory. The file holds no data, and the lock is released when the relay stops
or dies.

Each group (one token) has a directory `<state-dir>/<sha256 of the token's lowercase hex text, first 32 characters>/`, mode 0700:

- `log/<origin-hex>/<seq>.env` (the sequence number as 20 digits): one opaque envelope frame, stored once per
  group log, served above each member's cursor (excluding self-authored envelopes).
- `log/<origin-hex>/<from>-<to>.mf` (20 digits each): one author-signed manifest over the range `(from, to]`.
- `index.json` — per origin, the ranges that are `covered` and `lost`.
- `members.json` — per member id: `static` (the pinned key), `last_seen`, `cursors` and `delivered` per origin.
- `meta.json` — `last_completed_session`, `dormant_noted` and `created_at`.
- `registrations.json` — the origin registrations the members pushed.

Stop the relay first, then delete, then start it again: a running relay keeps the old state in memory and
fails on the missing directory. Deleting the state directory is safe for the data (members push what the relay lacks again from their own
cursors on the next session) but not free of side effects: it also deletes the member pins in `members.json`.
Every member then pins again on its next connection, and until then any device that holds the group token can
claim a member id. Wipe it only when you accept that.

## Limits and tuning

Defaults (override in `RelayConfig` when embedding; the CLI sets the connection limits with the flags below):

- **Frames:** frame ≤ 8 MiB, value ≤ 2 MiB, batch ≤ 1 000 changes (same as a LAN peer).
- **Log size:** log bytes limit 1 GiB per group with oldest-first eviction. Each file counts as its size rounded
  up to whole 4 KiB blocks, at least one block, so many small files cost what the disk charges for them.
- **Manifests:** at most 4 manifests cover one sequence number and 4096 are stored per origin. The 4096 cap
  never drops the only cover of an envelope that is still held, so the count can pass it by the number of held
  envelopes. The limit of 4 covers has no such exception.
  A session may offer 4096 new manifests.
- **Ranges:** each set of declared ranges (the covered and the lost ones of an origin) holds at most 1024
  ranges, and a group at most 16 384. A batch that would pass a cap stores nothing.
- **Members and time:** 32 members per token, dormant group marked after 30 days, storage reclaimed after 90 days.
  A group with no completed session and no pinned member counts from its creation (`created_at`).
- **Per session:** closed after 15 minutes, after 128 MiB (envelope frames and manifests) or after 20 000 stored
  envelopes or 4096 new manifests. A batch that passes one of these stores nothing and closes the session.
- **Connections:** 16 member sessions in all (`--max-connections`), 4 per source
  (`--max-connections-per-source`), 4 per group (`--max-connections-per-group`). A connection that has not
  passed the token check waits in a pool of 64 (`--max-pending`), 2 per source, and a source may open 8
  connections per 10 s (`--max-accepts-per-source`). A source starts one handshake per 10 s
  (`--handshake-interval-seconds`), and the relay starts 20 handshakes per second in all. A source is an IPv4
  address or an IPv6 /48 (the pool, the accept rate and the pacing) or /56 (member slots). `DESIGN.md` explains
  the order of the checks and the residual risk.
- **Refusal lines:** the log carries the first refusal of each kind at once and then one
  `suppressed=<n> window=60s` summary per minute, so a flood cannot fill the disk through the log.

## Operational notes

- The relay stores each pushed change once in the shared group log per origin.
  Members receive changes above their cursor; self-authored changes are skipped for
  delivery while advancing the author's cursor.
- The state directory is created owner-only (mode 0700); the relay refuses to
  start if the mode cannot be set. Member-to-key pins and cursors live in `members.json`
  there, so a restart does not let another device take over a member id.
- On Windows the relay does not check or set these modes (the 0700 state directory, and the 0600 key and token
  files): the operating system has no such mode bits. Keep the state directory and the secret files in a
  folder that only the relay's account can read.
- A member is active while it connected or completed a session within the last 30 days (`last_seen` in
  `members.json`). Only active members hold back the log: an envelope is deleted once every active member has
  it. A member that is not active no longer holds the log and finds a gap when it returns.
- Each connection is closed after 15 minutes, after the per-session ingest limits in "Limits and tuning", and
  when a message exceeds the 64 KiB Noise message size.
- If the sweep cannot write one group's files, it logs `sweep-error type=<exception>` and goes on with the other
  groups. A relay whose first sweep fails still starts.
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

`--trusted-proxy` fixes this. It takes a comma-separated list of proxy addresses (a CIDR range is accepted, but
list exact addresses; a `/0` range is refused):

```sh
relay ... --trusted-proxy 172.30.0.2
```

When the TCP peer is in that list, the relay reads `X-Forwarded-For` and counts the connection against the
rightmost address in it that is not itself a trusted proxy. Each proxy appends the address it received the
request from, so anything a client wrote in the header itself is to the left of that address and is never
read. When the TCP peer is not in the list, the header is ignored. Without the option the header is never
read. When the header is missing or holds something that is not an address, the proxy's address is used.
The limit of 16 connections in total still applies to all clients together.

List exact proxy addresses only. Any host in the list can claim any client address, so:

- Do not list a whole Docker network or a LAN range when other hosts can reach the relay from it. Give the
  proxy a fixed address, as `docker-compose.proxy.yml` does, and list only that address. Docker's gateway
  address (for example `172.17.0.1`) is never a proxy: published ports reach the relay from it.
- Do not publish the relay port when you trust a proxy. With Docker's port mapping, outside clients can
  reach the relay from the network's gateway address, and that address must not be in the list.

Without a trusted proxy you can raise the shared limits instead:

```sh
relay ... --handshake-interval-seconds 1 --max-connections-per-source 16
```

`--handshake-interval-seconds 0` turns handshake pacing off. A value that is not a whole number in range
(for example `-1` or `abc`) stops the relay with exit code 64 instead of falling back to the default.

The per-address key of an IPv4 client is its IPv4 address. An IPv6 client counts under its `/48` prefix for the
pending pool, the accept rate and the handshake pacing, and under its `/56` prefix for member slots. All
devices behind one `/48` therefore share one handshake pacing window.

Keep the relay port closed to the internet if you rely on a large value.

### IPv6 clients and Docker

Docker's userland proxy hands an IPv6 client of a published port to the container over IPv4, so the container
sees the network's gateway address instead of the client. The relay then counts every IPv6 client as one source,
and one IPv6 client that holds its 2 pending slots can keep every other IPv6 member out.

What was observed (Docker 29.9.2, a bridge network without IPv6, a throwaway container listening on the
published port, `netstat -tn` in the container's network to read the peer):

| Client | Peer address the container saw |
|---|---|
| `::1` on the host, to the published port | `172.21.0.1`, the network gateway |
| `127.0.0.1` on the host | `172.21.0.1`, the network gateway |
| the host's LAN address `192.168.1.3` | `192.168.1.3`, the client |

So IPv4 clients from other hosts keep their address, and an IPv6 client does not. The host had no global IPv6
address, so a real remote IPv6 client was not tested. In `docker-compose.proxy.yml` Caddy sits behind the same
published ports, so it sees the gateway too, and the relay counts every IPv6 client under that address: the proxy
file is no remedy by itself.

The remedy is an IPv6-enabled compose network, so that real client addresses reach the relay (or Caddy). It is
not on by default, because it can stop `docker compose up` on a host with IPv6 off or on a Docker engine without
an IPv6 address pool. Each compose file has a commented block to turn it on. **Not verified:** a test with a
client container on a second IPv6 network did not reach the published port, so this guide does not claim that
the block gives real client addresses. Check it on your host before you rely on it: connect a device and run
`docker run --rm --network container:whph-sync-relay busybox netstat -tn`. With `docker-compose.proxy.yml` the
relay's only peer is Caddy, so read Caddy's network instead: `container:whph-sync-relay-proxy`.

## Backup and restore

State lives in the `--state-dir` (`/data/relay-state` in the image). Back up three things:

1. The static key (`static.key` or `WHPH_RELAY_STATIC_KEY`). If it is lost, the fingerprint changes and every
   invitation and every paired device must be set up again.
2. `tokens.txt`.
3. The state directory. It is optional for the data (devices re-deliver from their own cursors), but it keeps
   cursors and member pins, so restoring it avoids re-delivery and keeps the one-key-per-member pins. Without it,
   every member pins again on its next connection (see "What is stored"). A restored old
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
never logged. The compose files rotate the container logs (`local` driver, 3 files of 10 MB for each service), so
the logs of a relay under attack cannot fill the disk.

## Troubleshooting

- **Exit 77, permission error:** the static key file and the token file must be mode `0600` and readable by
  uid 10001. The message names the file. For the Docker setup, repair the secrets directory with the image:
  `docker run --rm --user 0 --entrypoint sh -v "${WHPH_RELAY_SECRETS_DIR:-/etc/whph-relay}:/secrets" <image> -c 'chown 10001 /secrets/static.key /secrets/tokens.txt; chmod 0600 /secrets/static.key /secrets/tokens.txt'`.
- **Exit 75, state directory locked:** another relay process uses the same state directory. Stop it, or point
  this relay at its own directory. (The container restarts after exit 75 until the other one has stopped.)
- **Exit 70:** the listening socket closed after an error; the container restarts it.
- **Exit 64, configuration error:** one 64-character hex token per line, a 64-character hex key, and one key
  source (`--static-key-file` or `WHPH_RELAY_STATIC_KEY`, not both). A character that is not a hex digit,
  including a sign such as `+`, is refused.
- **HTTP 429 for a second device:** see the per-address limits above.
- **Token changes:** the relay reads `tokens.txt` at start, so restart it after an edit.
- **Disk:** each group log is capped at 1 GiB, oldest first; devices that fell behind see a gap and sync
  over LAN. Each token is one group, and a removed token's group stays until it is reclaimed after 90
  idle days, so size the volume as disk ≈ (tokens + tokens removed in the last 90 days) × 1 GiB (lower
  `logBytesLimit` when embedding to need less). Deleting a removed token's group directory frees its space
  at once. A full group holds up to about 262 000 small files, one inode each: check that the volume has
  enough inodes (on ext4, `mkfs.ext4 -i 4096` gives one per 4 KiB).
- **Read-only root file system** works if `/data/relay-state` is a writable volume.
