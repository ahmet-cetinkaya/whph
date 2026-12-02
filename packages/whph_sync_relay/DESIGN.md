# Relay storage design: shared per-group log with per-member cursors

Status: proposed (replaces per-member mailboxes). Spec change: FR-104, FR-106, FR-107, FR-110 (spec 0002).

## Why
A per-member mailbox only exists from a member's first connection. A late joiner gets no history, the relay vector never names the member's own origin (so it re-pushes everything), and an empty mailbox swept after 7 days silently drops a recipient. Storing every envelope once per group fixes all three and removes the per-recipient fan-out.

## Spec wording
- **FR-104:** the relay keeps one append-only envelope log per group plus a persisted cursor per pinned member. It never decrypts.
- **FR-106:** a member receives every logged envelope above its cursor, except envelopes it authored (`envelope.node == member`). The cursor is the highest contiguous acked seq per origin and advances only on `BatchAck`. A new member's cursor starts at the log floor. No delete-after-ack: deletion follows the minimum active cursor.
- **No silent loss:** see Lagging cursors.
- **FR-107:** caps are per group log, manifests included (see Caps).
- **FR-110:** see Session recording.

## Layout (group dir, mode 0700, name = sha256(token) prefix)
```
log/<origin hex>/<seq, 20 digits>.env   one encoded ChangeEnvelope
log/<origin hex>/<seq, 20 digits>.mf    its single author-signed manifest (optional)
index.json   { origin: { floor, top } }    floor = highest deleted seq, top = highest contiguous stored seq
members.json { memberHex: { static, cursors: {origin: seq}, lastSession } }   pins and cursors in one file
meta.json    { lastCompletedSession, dormant }
```
All files are written to a temp file, then renamed. The relay builds an in-memory index (per origin: sorted seqs, file sizes, running byte total) with one scan at startup. After that it never lists a directory on the request path, so a push or an ack is O(1) file operations.

## Origin naming and no re-push
The relay's `VectorExchange` reports `top[origin]` for every origin in the group log, including the connecting client's own. The client already pushes only what lies above the relay vector, so it uploads each envelope once. A gap below `top` is not advertised: `top` is the highest contiguous seq from the floor. A late joiner needs no re-push: it receives history from its cursor.

## Cursors
`cursors[member][origin]` is the highest contiguous seq the member acked (an ack that leaves a gap does not move it). Persisted in `members.json` after every N acks (default 50) and at session end, never before the ack arrives. A crash re-serves at most N batches (idempotent apply, FR-009). A member's cursor also advances past envelopes skipped as self-authored, so they do not pin retention.

## Retention and compaction
- An envelope is deleted when every active member's cursor is at or past it. Active = pinned and completed a session within `dormantAfter` (30 days). Compaction runs after each session and from the sweep, raising `floor`.
- A dormant member does not hold the log. If its cursor is below `floor` (dormant or cap eviction), see Lagging cursors.
- Pin GC: a member not seen for `reclaimAfter` (90 days) is removed from `members.json`, freeing its slot.

## Lagging cursors (no silent data loss)
For each origin, if any pinned member's cursor is below `floor[origin]`, the relay's `VectorExchange` advertises `min(lagging cursors)` instead of `top`. The author of that origin sees a lower relay frontier and re-pushes from it, and the relay re-stores those envelopes (raising `floor` back down only for them). The lagging member also receives an eviction count. If no author holds the data (author gone, store wiped), the member never advances past the gap; after two sessions with no progress it surfaces an FR-123-style relay-gap status and recovers by one LAN session. Advertising a lower frontier is bounded by the ingest caps.

## Caps (FR-107)
Per group: log bytes (default 256 MiB, oldest first, raising `floor` and counting members whose cursor fell below it), member count (default 32), manifests: stored once per (origin, from, to) while any covered envelope is kept, accepted only for ranges declared in the same batch, counted in the byte cap, dropped if one cannot fit in a frame with its envelope. Per session: 20,000 envelopes and 128 MiB ingested, 15 minute deadline, 10 s to finish the handshake, one outbound batch in flight, writes awaited with `flush`. Pacing keys on the /64 for IPv6.

## Session recording (FR-110)
A session is completed when the vector exchange finished and the transport then closed without a protocol error. `run` records it in a `finally` that checks that state, writes `lastCompletedSession`, and runs compaction. The sweep marks `dormant` at 30 days and removes the group at 90, from `meta.json` alone.

## Relay-leg message contract (for PR-2)
Relay sends: `Hello` answer, `UpdateRequired`, one `VectorExchange` (`top` per origin, empty `refetch`, empty `heldEpochs`), `ChangeBatchMessage` with exact `(s-1, s]` ranges and the manifests covering them.
Relay never sends: `OriginRegistry`, `KeyHandover`, key material, or `BatchAck` for pushed batches.
Relay accepts: `Hello` plus token, `OriginRegistry` (ignored), one `VectorExchange`, `ChangeBatchMessage`, `BatchAck`. `KeyHandover` or anything else closes the session.
Client relay mode must therefore: send no `KeyHandover`; not wait for a registry, handover or batch ack from the relay; use the relay vector as the upload frontier; ack each batch it applies; confirm delivery by the next session's `top`; close normally when done.

## Transport fixes in the build plan
Destroy the socket in `_onRemoteDone`; linear frame reassembly (one growing buffer, no per-chunk copy); outbound backpressure (one write queue, `await flush`, one pong, one batch in flight); handshake deadline; /64 pacing; bounded directory scans; pin GC; LOWs from the r2 review.

## PR-2 plan hand-off
The relay-leg contract above is copied into `.agents/plans/self-hosted-sync-relay.md` under PR-2.
