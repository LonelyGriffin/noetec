// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:async';

/// Serializes read-modify-write cycles per vault root: the per-vault `.noetec`
/// state files have no atomicity, so concurrent local updates to the same file
/// (invitations, trusted keys) must run strictly one at a time.
///
/// The chaining scheme registers the new head **synchronously, before**
/// awaiting the predecessor, so every waiter in the same burst chains onto the
/// most recent one and the actions run strictly one at a time. (Registering
/// the head *after* the await lets every waiter capture the same predecessor
/// and then resume together — interleaving their read-modify-write cycles.)
/// A predecessor's failure is never cascaded into the next action: each
/// operation reports its own failure.
final class PerVaultLock {
  final Map<String, Future<void>> _heads = {};

  /// Test-only: the number of vault roots with a live (non-finished) chain —
  /// used by the concurrency tests to assert that finished chains release
  /// their map entry. Not part of the production API.
  int get debugHeadCount => _heads.length;

  Future<T> run<T>(String vaultRootPath, Future<T> Function() action) async {
    final previous = _heads[vaultRootPath];
    final owner = Completer<void>();
    _heads[vaultRootPath] = owner.future; // new head first
    try {
      if (previous != null) {
        try {
          await previous;
        } catch (_) {
          // The previous operation reports its own failure; do not cascade it
          // into unrelated actions.
        }
      }
      return await action();
    } finally {
      owner.complete();
      // Release the finished chain's head so the map does not grow with the
      // number of vault roots ever touched. Registration is synchronous
      // before the await, so a successor that chained onto us has already
      // replaced the head; a still-matching head means ours is the chain
      // tail. This runs synchronously with the completion (no whenComplete on
      // the returned future), so it cannot detach a successor's wait.
      if (identical(_heads[vaultRootPath], owner.future)) {
        // The removed value is the chain's own (completed) future — nothing
        // awaits it anymore, so it is deliberately unawaited.
        unawaited(_heads.remove(vaultRootPath));
      }
    }
  }
}
