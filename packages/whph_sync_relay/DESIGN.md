# Relay storage design: shared per-group log with per-member cursors

Status: proposed (replaces per-member mailboxes). Spec change: FR-104, FR-106, FR-107, FR-110 (spec 0002).

## Why
A per-member mailbox only exists from a member's first connection. A late joiner gets no history, the relay vector never names the member's own origin (so it re-pushes everything), and an empty mailbox swept after 7 days silently drops a recipient. Storing every envelope once per group fixes all three and removes the per-recipient fan-out.

## Spec wording
- **FR-104:** the relay keeps one append-only envelope log per group plus a persisted cursor per pinned member. It never decrypts.
- **FR-106:** a member receives every logged envelope above its cursor, except envelopes it authored (`envelope.node == member`). The cursor advances only on `BatchAck` for that batch (at-least-once). A new member's cursor starts at the log floor, so it receives retained history.
- **FR-107:** caps are per group, not per mailbox (see Caps).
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
`cursors[member][origin]` is the highest seq the member acked. Persisted in `members.json` after every N acks (default 50) and at session end, never before the ack arrives. A crash re-serves at most N batches (idempotent apply, FR-009). A member's cursor also advances past envelopes skipped as self-authored, so they do not pin retention.

## Retention and compaction
- An envelope is deleted when every active member's cursor is at or past it. Active = pinned and completed a session within `dormantAfter` (30 days). Compaction runs after each session and from the sweep, raising `floor`.
- A dormant member does not hold the log. If it returns below `floor`, the relay serves from `floor`; the gap is surfaced as an eviction count in the next session (status only), and the member recovers by LAN.
- Pin GC: a member not seen for `reclaimAfter` (90 days) is removed from `members.json`, freeing its slot.

## Caps (FR-107)
Per group: log bytes (default 256 MiB, oldest first, raising `floor` and counting members whose cursor fell below it), member count (default 32), manifests (one per envelope, counted in the byte cap, dropped if one cannot fit in a frame together with its envelope). Per session: 20,000 envelopes and 128 MiB ingested, 15 minute deadline, 10 s to finish the handshake, one outbound batch in flight, writes awaited with `flush`. Pacing keys on the /64 for IPv6.

## Session recording (FR-110)
A session is completed when the vector exchange finished and the transport then closed without a protocol error. `run` records it in a `finally` that checks that state, writes `lastCompletedSession`, and runs compaction. The sweep marks `dormant` at 30 days and removes the group at 90, from `meta.json` alone.

## Relay-leg message contract (for PR-2)
Relay sends: `Hello` answer, `UpdateRequired`, one `VectorExchange` (`top` per origin, empty `refetch`, empty `heldEpochs`), `ChangeBatchMessage` with exact `(s-1, s]` ranges and the manifests covering them.
Relay never sends: `OriginRegistry`, `KeyHandover`, key material, or `BatchAck` for pushed batches.
Relay accepts: `Hello` plus token, `OriginRegistry` (ignored), one `VectorExchange`, `ChangeBatchMessage`, `BatchAck`. `KeyHandover` or anything else closes the session.
Client relay mode must therefore: send no `KeyHandover`; not wait for a registry, handover or batch ack from the relay; use the relay vector as the upload frontier; ack each batch it applies; confirm delivery by the next session's `top`; close normally when done.
