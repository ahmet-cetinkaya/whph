import 'dart:io';

/// Restricts [directory] to its owner (mode 0700) on POSIX hosts. Mailbox
/// metadata (member ids, sizes, timing) must not be readable by other local
/// users (FR-109/FR-120). Files below inherit the protection: other users
/// cannot traverse the directory.
///
/// Throws [FileSystemException] when the mode cannot be set, so the relay
/// refuses to run with a world-readable state directory.
void restrictToOwner(Directory directory) {
  if (Platform.isWindows) return;
  final result = Process.runSync('chmod', ['700', directory.path]);
  if (result.exitCode != 0) {
    throw FileSystemException('cannot restrict state directory to its owner (chmod 700)', directory.path);
  }
}
