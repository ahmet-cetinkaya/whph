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

## Layout (state dir, group dirs mode 0700)
```
<state-dir>/.lock        exclusive lock of the relay process (relay_server.dart `_lockStateDirectory`); no data
<state-dir>/<group>/     group dir, name = first 32 hex characters of sha256(token hex) (relay_server.dart `_groupDirName`)
  log/<origin hex, 32>/<seq, 20 digits>.env             one encoded ChangeEnvelope
  log/<origin hex, 32>/<from, 20 digits>-<to, 20 digits>.mf   one author-signed manifest over (from, to]
  index.json          { origin: { covered: [[lo,hi]..], lost: [[lo,hi]..] } }   persisted per accepted batch; survives compaction
  members.json        { memberId: { static, last_seen, cursors: {origin: seq}, delivered: {origin: seq} } }   pins and cursors in one file
  meta.json           { last_completed_session, dormant_noted, created_at }
  registrations.json  [ { o: origin, p: member public key, h: created HLC, s: signature } ]
```
The file and field names are the ones the code writes (group_log.dart: `_loadMeta`/`_writeMeta`, `_loadMembers`/`_writeMembers`, `_writeIndexIfDirty`, `_Member.toJson`, `_writeRegistrations`).
All files are written to a temp file, then renamed. The relay builds an in-memory index (per origin: sorted seqs, file sizes, running byte total) with one scan at startup. After that it never lists a directory on the request path, so a push or an ack is O(1) file operations.

**State directory lock (D20).** `start()` takes an exclusive `RandomAccessFile.lock` on `<state-dir>/.lock` before it opens any group, because opening a group deletes the unfinished `.tmp` files of its log (group_log.dart `_indexFile`). A second relay process on the same directory exits with code 75. On POSIX the lock belongs to the process, so a second relay in the same process is not refused and closing it drops the lock for both; the tests use child processes. `stop()` releases the lock before the aborted sessions finish their last member-file writes, so a caller that hands the directory to another process must exit first, as the relay command does. A network file system without lock support (NFS with `nolock`, or no lock daemon) either fails the start or protects one host only.

**Windows.** The relay does not set the 0700 mode on the state directory (owner_only.dart:11) and does not check the 0600 mode of the key and token files (`_isOwnerOnly` in bin/relay.dart): Windows has no such mode bits. The operator keeps those paths in a folder that only the relay's account can read.

**Wiping the state directory** deletes the member pins in `members.json` together with the cursors. The next connection of each member pins its key again (`checkOrPin`, group_log.dart:138), so until every member has connected, any device that holds the group token can claim a member id.

## Origin naming and no re-push
The relay's `VectorExchange` reports `top[origin]` for every origin in the group log, including the connecting client's own. The client already pushes only what lies above the relay vector, so it uploads each envelope once. A gap below `top` is not advertised: `top` is the highest contiguous seq from the floor. A late joiner needs no re-push: it receives history from its cursor.

## Cursors
`cursors[member][origin]` is the highest contiguous seq the member acked (an ack that leaves a gap does not move it). Persisted in `members.json` after every N acks (default 50), at session end and when the relay stops, never before the ack arrives. A crash re-serves at most N batches (idempotent apply, FR-009). A member's cursor also advances past envelopes skipped as self-authored, so they do not pin retention.

## Retention and compaction
- An envelope is deleted when every active member's cursor is at or past it. Active = pinned and seen within `dormantAfter` (30 days): `last_seen` is refreshed when the member connects with its pinned key (`checkOrPin`, group_log.dart:143) and when it completes a session (`recordCompletedSession`, :590), and `_isActive` (:684) compares it with `dormantAfter`. A connection that never completes a session therefore keeps a member active. Compaction runs after each session and from the sweep, raising `floor`.
- A dormant member does not hold the log. If its cursor is below `floor` (dormant or cap eviction), see Lagging cursors.
- Pin GC: a member not seen for `reclaimAfter` (90 days) is removed from `members.json`, freeing its slot (`_gcPins`, group_log.dart:844-847).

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
Per group:
- **Log bytes:** default 1 GiB, oldest first, raising `floor` and counting members whose cursor fell below it. Each envelope and manifest file is charged at its disk cost: its length rounded up to whole 4 KiB blocks, at least one block (group_log.dart:70-75). The limit is therefore about the disk the group can use, not the sum of the payload bytes. README, "Troubleshooting", gives the sizing rule: disk ≈ (tokens + tokens removed in the last 90 days) × 1 GiB, and about 262 000 small files and inodes per full group.
- **Members:** 32 (`memberCountLimit`).
- **Manifests:** stored once per (origin, from, to) as `<from>-<to>.mf` while any covered envelope is kept, accepted only when they cover an envelope pushed in the same batch (a batch with an envelope that neither its manifests nor a held one covers is refused), counted in the byte cap, and dropped if one cannot fit in a frame with its envelope. At most 4 cover one seq (`maxManifestsCoveringSeq`), and at most 4096 are kept per origin (`maxManifestsPerOrigin`). A manifest that is the only cover of an arriving or held envelope is kept past both caps, so the count is bounded by the cap plus the held envelopes, and an author at the cap still syncs new envelopes. A batch that is refused as a whole changes no file. A batch writes its manifests before its envelopes, so a kill or a full disk cannot leave an envelope that every receiver refuses; an orphan manifest is pruned at the next compaction. An envelope that has no manifest (written by an older relay) is discarded when it is about to be served, and its seq is marked lost so that its author pushes it again.
- **Ranges:** each set of ranges (`covered`, `lost`) of an origin holds at most 1024 ranges, and a group at most 16 384. A batch that would pass a cap keeps only the frames that continue, without a gap, the vector the relay gives authors; the frames further ahead are not stored, their manifests and the declared ranges above that point are not recorded, and they arrive again when the upload reaches them. Without this an author with many edited cells is refused for good, because it pushes each newer version early. Until that later batch, a member that pulls can be past a replaced version and not yet have the newer one. A batch that passes a cap even so is refused before any write. The first range of a set does not count against the group cap.

Per session: 20,000 stored envelopes, 4096 new manifests and 128 MiB ingested (envelope frames and manifest bytes; `_countIngest`, relay_server.dart:1003-1015), 15 minute deadline, 10 s from accept to the group token check, one outbound batch in flight, writes awaited with `flush`. A batch that passes one of these stores nothing: the caps are checked before the first write, so the session closes with no partial batch. Before this was so, a batch over the cap stored up to the cap. Connection limits: see below.

**The relay does not check manifest signatures (N2).** It does not know the group id, so it cannot verify `OriginRegistry` signatures or the signatures in manifests. A token holder who is a pinned member can store a forged manifest that covers an envelope, and the cap of 4 covers per seq then lets forged covers take the places of the real one; the serving path hands the receiving client the first covers in listing order, and the client verifies the signatures and refuses a forged one. Forged covers can therefore keep a member from applying an envelope, but only a token holder can plant them, and the remedy is the one for any hostile insider: revoke the member and rotate the token. A log written before the 4-cover rule can hold more covers per seq; the relay serves the first 4.

**Known limits of the caps.**
- Evictions run after the batch declared its ranges and again after each stored manifest, and their only growth of `lost` is copying covered ranges into it, so `lost` can reach about twice the range cap per origin and per group.
- The log can pass `logBytesLimit` by one batch (at most one 8 MiB frame) until the end of the store.
- The envelope decoder caps only the ciphertext (2 MiB + 64 bytes). Table, key, column and node fields are not length-capped, and the relay has no per-envelope frame cap on ingest, so a hostile envelope near 8 MiB can be stored. It is served without a cover, and the receiver refuses it alone.
- A refill batch (a re-push of a lost seq) is checked for room with the manifests it stores, so it either fits or is refused as a whole. A refusal sets cap pressure.
- The coverage check (`_declared`) is O(manifests × envelopes) per batch, about 10^6 comparisons at the caps.

## Connection limits (FR-103)
The relay accepts TCP itself and reads the request head with a size and time cap (ADR 0001).
- **Pending pool:** a connection is pending from accept until its group token check passes. At most 64 are pending, 2 per source; a source may open 8 connections per 10 s. When the pool is full, a new connection evicts an older one: the oldest whose Noise handshake has not started, while started handshakes fill less than half the pool, and else the oldest. Handshakes start at a bounded rate (below), new connections do not, so while started handshakes fill less than half the pool, a flood of new connections cannot cut a member's handshake short. An attacker who keeps about 32 silent handshakes open (about 32 /48 sources every 10 s) brings eviction back to oldest first. In a comparison run during such a flood, a member whose every send waits 300 ms was cut off in 3 of 3 runs when the oldest connection always went, and got in with this rule; the test suite runs only this rule. The half-pool cap keeps silent started handshakes from crowding out new connections.
- **Order after the head:** per-source checks, then pacing (one handshake per source per 10 s), then a global budget of 20 handshakes per second with a burst of 40, then the WebSocket upgrade and the Noise handshake. A refusal by pacing or by the budget does not restart the source's pacing wait. The static key is derived once at start.
- **Member slots:** only a connection that passed the token check takes one: 16 in all, 4 per source, 4 per group. A connection over one of these limits is told `Busy` and closed, so the app tries again later instead of reporting a refused device.
- **Sources:** an IPv6 /48 for the pending pool, the accept rate and pacing; a /56 for member slots. IPv4 counts per address. Behind a trusted proxy the forwarded client counts, and only after the head is read.
- **Socket buffers:** the relay asks the kernel for 64 KiB per direction while a connection is pending and 256 KiB once it is admitted (Linux doubles both). This bounds the kernel memory of each socket. A member then uploads and downloads about 256 KiB per round trip. Before admission, a peer may have at most two of the largest handshake messages buffered (about 16 KiB); more closes the connection, because its client sends one message and waits. Pings get no pong before admission, and a fifth ping or pong closes the connection with 1008.
- **Trusted proxies:** list exact proxy addresses only, never a range that holds other hosts (a Docker network or its gateway). `ProxyRange.parse` refuses a `/0` range. Docker shows an IPv6 client of a published port as the network gateway, so IPv6 clients of a Docker deployment share one source (observed, in README, "IPv6 clients and Docker"). An IPv6-enabled compose network is expected to remove this; that is not verified.
- **Listener:** if the listening socket closes after an error, the relay logs `listener-closed` and the process exits with code 70, so the container restarts it.
- **Residual risk:**
  - An attacker with many /48 sources can still evict a client before its head is read, or use the handshake budget, so that members wait. The budget is 20 handshakes per second and each source may start one per 10 s, so about 200 IPv4 sources (or /48 IPv6 prefixes) keep the budget empty. This is accepted: the cost is waiting members, not lost data.
  - Behind a trusted proxy, connections enter the pending pool before their forwarded client is known, so one client that opens connections fast enough can evict others. Set a per-client connection limit in the proxy.
  - A token holder still cannot hold more than 4 member slots.

**Memory bound.** The sum below counts live data and kernel socket buffers, which a cgroup v2 container is charged for. One socket read returns what the kernel has queued, and the Dart SDK keeps reading while more arrives, up to 4 MiB plus one read. A sender on another host fills a 512 KiB buffer once per round trip, so a read stays near that size; a sender on the same host, such as a proxy container, can keep refilling it during the loop. Per member session at its peak, in the same-host case:
- kernel socket buffers: 512 KiB each way, 1 MiB;
- one read of up to about 4.5 MiB, and a reassembly buffer of the same size that the transport keeps while the session has not consumed it: 9 MiB; a drained buffer over 256 KiB is replaced by a 4 KiB one;
- transport inbox, 16 messages of at most 64 KiB: 1 MiB;
- while it receives, the `SecureChannel` inbound frame or its decoded message, at most 8 MiB, plus the outbound batch in flight, kept until its ack, at most 6 MiB (the 8 MiB frame budget less 2 MiB; a hostile envelope that fills a whole frame is served alone and can make it about 8 MiB): 14 MiB, or 16 MiB in that case. While it sends instead, the batch and its encoded frame: 12 MiB.

That is 25 MiB per session (27 MiB with such an envelope), and 400 MiB for 16 sessions (432 MiB). Decoding one frame briefly holds its contiguous copy too; one decode runs at a time on the single isolate, so that adds 16 MiB once. A pending connection holds at most 256 KiB of kernel buffers and about 16 KiB of buffered data (more closes it), so the pool takes about 20 MiB; the read that brought too much is garbage at once, one at a time, about 5 MiB. The idle relay binary uses 12 MiB RSS. The total, about 455 MiB (about 490 MiB if every session holds such an envelope), fits the 512 MiB `mem_limit`. With senders on other hosts, reads stay near 512 KiB, a session takes about 18 MiB, and the total is about 370 MiB.

## Session recording (FR-110)
A session is completed when the vector exchange finished and the transport then closed without a protocol error. `run` records it in a `finally` that checks that state, writes `lastCompletedSession`, and runs compaction. The sweep marks the group dormant at 30 days and reclaims it at 90 days after its newest activity (`_lastActivity`): the newest of `last_completed_session` and the `last_seen` of any member. Reclaiming empties the log and keeps the directory and its JSON files. A group with neither counts from its creation; `created_at` is written to `meta.json` when the group is created, and a group stored without it gets the load time and writes it at once, so a restart does not reset the clock. A sweep that fails for one group is logged as `sweep-error type=<exception>` and the other groups are still swept.

## Relay-leg message contract (for PR-2)
Relay sends, in this order: the `Hello` answer or `UpdateRequired`; after the client's `VectorExchange`, one `OriginRegistry` (every registration members pushed, possibly empty), one `VectorExchange` (`top` per origin, empty `refetch`, empty `heldEpochs`), `RelayGap` when the member has a gap; then `ChangeBatchMessage`s with exact `(s-1, s]` ranges and the manifests covering them, one in flight; and finally one empty `ChangeBatchMessage` as an end marker, sent once after the last batch was acknowledged (at once when nothing is pending). It answers every `ChangeBatchMessage` the client pushed with a `BatchAck` after storing it, so the client's window and its own end marker complete and the client knows the relay holds what it sent.
Relay never sends: `KeyHandover` or key material.
Relay accepts: `Hello` plus token, `OriginRegistry` (stored, passed on to the next member; the client verifies the signatures, the relay does not know the group. Only an exact duplicate is dropped, so a bad row for an origin never hides the real one. At most 4096 rows per group, rows beyond that are dropped and logged; a session may offer at most 1024 rows, more closes it), one `VectorExchange`, `ChangeBatchMessage`, `BatchAck`. `KeyHandover` or anything else closes the session.
What a member serves is fixed at the vector exchange: the relay takes a snapshot of its tops then, so an envelope the member relays later in the same session is never served back to it.
A manifest in a pushed batch is kept when it covers an envelope pushed in that batch; it may reach beyond the batch's declared ranges, because authors split batches by size and count and sign one manifest over a longer run.
Client relay mode must therefore: send no `KeyHandover`, and empty `heldEpochs` and `refetch`; read the registry message before the vector; use the relay vector as the upload frontier; ack each batch it applies and the end marker; treat the `BatchAck`s as storage confirmation; close normally when both end markers are acknowledged.

## Transport fixes in the build plan
Destroy the socket in `_onRemoteDone`; linear frame reassembly (one growing buffer, no per-chunk copy); outbound backpressure (one write queue, `await flush`, one pong, one batch in flight); handshake deadline; per-source pacing; bounded directory scans; pin GC; LOWs from the r2 review.

## PR-2 plan hand-off
The relay-leg contract above is copied into `.agents/plans/self-hosted-sync-relay.md` under PR-2.
