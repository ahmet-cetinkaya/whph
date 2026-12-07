# whph-sync-relay

An optional, self-hosted store-and-forward relay for WHPH sync. The sync
engine stays LAN-first and works fully without this relay (FR-070); the relay
exports for device pairs that are never online together.

The relay cannot read your data: it forwards and stores envelope frames it
cannot decrypt. It does see sync metadata (table names, row ids, member ids,
sizes, timing) — the full enumeration is in the app repo's
`.agents/changes/0002-self-hosted-sync-relay/spec.md` (FR-120).

## Docker Setup

1. Place your static key in `static.key` and group tokens in `tokens.txt`, next to `docker-compose.yml`. The container runs as uid 10001 and the relay refuses a key file that is not mode 0600, so run `sudo chown 10001 static.key tokens.txt && chmod 0600 static.key tokens.txt`. A file owned by another user fails with `Permission denied` when the relay opens it.
2. Run via Docker Compose:
   ```sh
   docker compose up -d
   ```

Pre-built Docker images are published automatically to `ghcr.io/ahmet-cetinkaya/whph-sync-relay` on release tags.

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
   ./whph_sync_relay --port 8787 --state-dir ./relay-state \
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
≤ 2 MiB, batch ≤ 1 000 changes (same as a LAN peer), log bytes limit 256 MiB with
oldest-first eviction, 32 members per token, dormant group marked after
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
