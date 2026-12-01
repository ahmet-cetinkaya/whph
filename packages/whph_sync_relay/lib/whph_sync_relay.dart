/// Self-hosted store-and-forward sync relay for WHPH.
///
/// Spec: `.agents/changes/0002-self-hosted-sync-relay/spec.md`.
/// The relay terminates one Noise `XX` session per client connection (its
/// static key pinned by the client from the invitation, FR-121) and forwards
/// envelope frames between member sessions through per-member mailboxes it
/// cannot decrypt (FR-104, FR-104a: it never receives `KeyHandover`).
library;

export 'src/relay_config.dart';
export 'src/relay_server.dart';
export 'src/mailbox_store.dart';
export 'src/web_socket_transport.dart';
