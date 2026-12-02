# whph-sync-relay

An optional, self-hosted store-and-forward relay for WHPH sync. The sync
engine stays LAN-first and works fully without this relay (FR-070); the relay
exists for device pairs that are never online together.

The relay cannot read your data: it forwards and stores envelope frames it
cannot decrypt. It does see sync metadata (table names, row ids, member ids,
sizes, timing) — the full enumeration is in the app repo's
`.agents/changes/0002-self-hosted-sync-relay/spec.md` (FR-120).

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
```

- `<token-hex>`: one line of `tokens.txt` (secret: treat like a pairing
  code; rotate by generating a new token and sharing a fresh invitation).
- `<relay-fingerprint-hex>`: the fingerprint printed at startup (and by
  `--gen-key`). Clients pin it, so a man-in-the-middle on the relay hostname
  cannot capture the token (FR-121).

## What is stored

`<state-dir>/<token-prefix>/`:

- `mailbox/<member-id>/<origin>-<from>-<to+1>.env` — opaque envelope frames,
  deleted after the receiving member acks the session that delivered them
  (at-least-once; re-delivery is harmless).
- `meta.json` — last completed session and dormancy flags (ids and counts
  only).

The directory can be wiped at any time: members re-deliver from their own
cursors on the next session; only delivery latency is affected.

## Limits and tuning

Defaults (override in `RelayConfig` when embedding): frame ≤ 8 MiB, value
≤ 2 MiB, batch ≤ 1 000 changes (same as a LAN peer), mailbox 256 MiB with
oldest-first eviction, 32 mailboxes per token, dormant group marked after
30 days, storage reclaimed after 90 days.

## Operational notes

- The relay learns a group's members from the devices that have connected:
  it stores each pushed change for every member that already has a mailbox
  (never back to the pusher or the author). A device that connects for the
  first time starts with an empty mailbox and receives changes pushed after
  that point; earlier history reaches it from a direct LAN session.
- The state directory is created owner-only (mode 0700); the relay refuses to
  start if the mode cannot be set. Member-to-key pins live in `pins.json`
  there, so a restart does not let another device take over a member id.
- Each connection is closed after 15 minutes, after 128 MiB or 20 000
  envelopes pushed, and when a message exceeds the 64 KiB Noise message size.
  Running behind a reverse proxy is optional; if you do, keep its idle and
  body limits at least this generous.
- Log lines (stderr) carry reason categories and counts only: refusals
  (`auth-failed`, `pin-mismatch`, `mailbox-cap`, ...), session outcomes and
  eviction counts. Tokens, keys and envelope content are never logged.

- After a group-key rotation, a member that only ever reaches the group
  through the relay needs one direct LAN session (or re-pairing) to receive
  the new epoch keys — key material never travels through the relay
  (FR-104a/FR-123 in the spec). The app surfaces this as a status.
- The relay is honest-but-untrusted: a compromised relay can drop data while
  reporting success. The remedy is a LAN-direct session or re-pairing
  (FR-122 residual risk).
- Restart or wipe: see "What is stored".
