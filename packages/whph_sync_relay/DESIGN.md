# Relay storage design: shared per-group log with per-member cursors

Status: implemented (replaced per-member mailboxes). Spec change: FR-104, FR-106, FR-107, FR-110 (spec 0002).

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
index.json   { origin: { covered: [[lo,hi]..], lost: [[lo,hi]..] } }   persisted per accepted batch; survives compaction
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

## Coverage and declared ranges
`covered` holds the seqs of an origin that the relay holds, delivered and compacted, or that the author declared. A pushed batch declares `(from, to]`; seqs in it without an envelope are superseded cells, not missing data. The declaration is cut at the highest envelope the batch carries for that origin, so it cannot claim more than the data pushed. `top` is the highest seq where `covered` is contiguous from 1, so normal holes never stop it. A declaration is unauthenticated, like any push by a token holder; clients still verify manifest signatures.

## Lagging members (state machine, reviewed by an independent advisor)
Per member and origin the relay keeps two positions:
- `held`: highest seq the member provably holds contiguously. It moves by ack only across seqs that are not lost, or by the member's own vector claim (a LAN session may have filled a gap). A claim below `held` is believed and lowers it: the client lost or reset data.
- `delivered`: highest seq the relay served and the member acked. Serving starts at `delivered`, so nothing is re-served; it passes lost ranges, because lost data cannot be served. Invariant `held <= delivered`.

`lost` holds seqs the relay removed while a member still lacked them (cap eviction, unreadable file, compaction past a dormant member, a claim below `held`). A member with a lost seq above its `held` is in gap status.

- **Compaction** deletes seqs at or below the minimum `delivered` of active members, so a gap member never pins it. Before deleting, the lost marks are written to `index.json`; a crash can lose files but never a mark. A dormant member's range `(delivered, deleted]` is marked lost.
- **Pruning `lost`** only up to the minimum `held` of all pinned members (not only active ones), so a returning sleeper still sees its gap.
- **Refill:** when an author's re-push stores a lost seq, every member with `held` below it gets `delivered = min(delivered, seq - 1)` and a new generation. An ack from a session of an older generation cannot raise `delivered` again. A seq with both a file and a lost mark at startup is treated as a refill.
- **Advertised vector:** `top`, lowered to `(lowest lost seq that an active member lacks) - 1` only when `capPressure` is off. `capPressure` turns on when a cap eviction happens or when a re-push of lost data is refused for lack of room, and off when the log is under half the cap (recomputed at startup). So the relay never asks for re-pushes it would refuse, and with a full cap authors push only above `top`.
- **Ingest cap:** only envelopes that were stored count toward the per-session envelope cap; the byte cap counts everything.
- **Gap status reaches the client:** after the relay's `VectorExchange` the relay sends `RelayGap` (message tag 13): per origin the lost ranges `(from, to]` the member lacks. Only the relay sends it, only when non-empty. The core records the ranges in `SessionStats.relayLost` and the session completes normally; the app shows "sync over LAN" and clears the status when its own vector later covers the range, or a re-push fills it.

## Declared ranges and the insider limit
**Threat model.** Protected: an outsider without the token, and the relay operator (envelopes stay encrypted and signed, the operator cannot read or forge data; it can only drop it, which FR-122 states). Trusted: a paired member. Group members are the user's own devices that hold the group token, and the core already trusts them as direct peers. A member that pre-claims coverage can therefore suppress other devices' data at the relay; the remedy is to revoke that member and rotate the token.

Coverage declarations are unauthenticated: the relay does not know the group id, so it cannot verify `OriginRegistry` signatures, and `envelope.node` is chosen by the sender. A range is accepted only if it starts at or below the origin's current `top` and ends at the highest seq pushed in the batch. A token holder who is a pinned member can still claim coverage for another origin's future seqs. That is the same trust the core gives any direct peer, and it cannot be removed without giving the relay the group id and verifying registrations (a spec decision, option for a later round). Response to a hostile insider: revoke the member and rotate the token (a new token is a new group directory). An owner pin on origins was considered and rejected: it breaks relayed origins (non-authors declare holes for origins they only relay), and group switches re-author onto an origin with a different `node`.

## Caps (FR-107)
Per group: log bytes (default 256 MiB, oldest first, raising `floor` and counting members whose cursor fell below it), member count (default 32), manifests: stored once per (origin, from, to) file `<from>-<to>.mf` while any covered envelope is kept, accepted only for ranges declared in the same batch, counted in the byte cap, dropped if one cannot fit in a frame with its envelope. Per session: 20,000 envelopes and 128 MiB ingested, 15 minute deadline, 10 s to finish the handshake, one outbound batch in flight, writes awaited with `flush`. Pacing keys on the /64 for IPv6.

## Session recording (FR-110)
A session is completed when the vector exchange finished and the transport then closed without a protocol error. `run` records it in a `finally` that checks that state, writes `lastCompletedSession`, and runs compaction. The sweep marks `dormant` at 30 days and removes the group at 90, from `meta.json` alone.

## Relay-leg message contract (for PR-2)
Relay sends, in this order: the `Hello` answer or `UpdateRequired`; after the client's `VectorExchange`, one `OriginRegistry` (every registration members pushed, possibly empty), one `VectorExchange` (`top` per origin, empty `refetch`, empty `heldEpochs`), `RelayGap` when the member has a gap; then `ChangeBatchMessage`s with exact `(s-1, s]` ranges and the manifests covering them, one in flight; and finally one empty `ChangeBatchMessage` as an end marker, sent once after the last batch was acknowledged (at once when nothing is pending). It answers every `ChangeBatchMessage` the client pushed with a `BatchAck` after storing it, so the client's window and its own end marker complete and the client knows the relay holds what it sent.
Relay never sends: `KeyHandover` or key material.
Relay accepts: `Hello` plus token, `OriginRegistry` (stored, passed on to the next member; the client verifies the signatures, the relay does not know the group. Only an exact duplicate is dropped, so a bad row for an origin never hides the real one. At most 4096 rows per group, rows beyond that are dropped and logged; a session may offer at most 1024 rows, more closes it), one `VectorExchange`, `ChangeBatchMessage`, `BatchAck`. `KeyHandover` or anything else closes the session.
What a member serves is fixed at the vector exchange: the relay takes a snapshot of its tops then, so an envelope the member relays later in the same session is never served back to it.
A manifest in a pushed batch is kept when it covers an envelope pushed in that batch; it may reach beyond the batch's declared ranges, because authors split batches by size and count and sign one manifest over a longer run.
Client relay mode must therefore: send no `KeyHandover`, and empty `heldEpochs` and `refetch`; read the registry message before the vector; use the relay vector as the upload frontier; ack each batch it applies and the end marker; treat the `BatchAck`s as storage confirmation; close normally when both end markers are acknowledged.

## Transport fixes in the build plan
Destroy the socket in `_onRemoteDone`; linear frame reassembly (one growing buffer, no per-chunk copy); outbound backpressure (one write queue, `await flush`, one pong, one batch in flight); handshake deadline; /64 pacing; bounded directory scans; pin GC; LOWs from the r2 review.

## PR-2 plan hand-off
The relay-leg contract above is copied into `.agents/plans/self-hosted-sync-relay.md` under PR-2.
