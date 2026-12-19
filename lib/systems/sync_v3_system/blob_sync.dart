// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Blob delivery across a sync transport (docs/contracts/content-addressed-blobs-v1.md
// §4–§5, STORAGE_REDESIGN_PLAN.md §10): a signed transaction may arrive
// before its referenced object. That is a waiting state, never a signature
// failure — the transaction applies normally and the reference is reported
// pending until the object verifies. Delivery is incremental (the object is
// never required in memory), the size and hash are verified before the
// object becomes visible under its content-addressed name, a corrupt or
// short delivery is rejected without touching anything else, and repeated
// delivery is idempotent. A permanently missing object is an availability
// failure to report, not a reason to substitute a different object.

import 'package:noetec/entity/page/schema/blob_reference.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/systems/sync_v3_system/blob_store.dart';
import 'package:noetec/systems/sync_v3_system/sync_transport.dart';

/// One entry of a blob-reference scan: either a parsed typed reference or a
/// defect describing why an inline value that claims to be a blob reference
/// cannot name an object.
final class BlobScanEntry {
  BlobScanEntry.reference(BlobReference this.reference) : defect = null;

  BlobScanEntry.defect(String this.defect) : reference = null;

  final BlobReference? reference;

  /// Why this inline value is not a usable reference (malformed hash, unsafe
  /// size, type-confused known member, unsupported algorithm, §3).
  final String? defect;
}

/// Extracts the typed blob references a transaction carries in its content
/// changes (create changes and `content` field changes). A blob inline
/// inside a validly signed transaction is scanned leniently per entry: a
/// malformed reference becomes a defect rather than failing the whole
/// transaction — the transaction's signature is unaffected by descriptive
/// content, and no object may be guessed from a malformed reference (§3).
List<BlobScanEntry> scanBlobReferences(SyncTransaction transaction) {
  final out = <BlobScanEntry>[];

  void scanContent(Object? content, String where) {
    if (content is! List<Object?>) {
      return;
    }
    for (final inline in content) {
      if (inline is! Map<String, Object?> || inline['type'] != 'blob') {
        continue;
      }
      try {
        out.add(
          BlobScanEntry.reference(
            BlobReference.fromJson({
              for (final entry in inline.entries)
                if (entry.key != 'type') entry.key: entry.value,
            }),
          ),
        );
      } on ArgumentError catch (e) {
        out.add(BlobScanEntry.defect('$where: $e'));
      }
    }
  }

  for (final change in transaction.changes) {
    if (change is CreateBlockChange) {
      scanContent(change.content, 'create of block ${change.blockId}');
    } else if (change is FieldValueChange && change.field == 'content') {
      scanContent(change.value, 'content change of block ${change.blockId}');
    }
  }
  return out;
}

/// The waiting state of one referenced object (§5).
enum BlobAvailability {
  /// The verified object is stored locally.
  available,

  /// The reference is valid but its object has not been delivered yet;
  /// re-request it from the shared folder, server, or peers.
  pending,
}

/// The result of one blob delivery round.
final class BlobSyncOutcome {
  const BlobSyncOutcome({this.fetched = const [], this.alreadyAvailable = const [], this.pending = const [], this.rejected = const [], this.defects = const []});

  /// No blob store wired: nothing was requested or delivered.
  static const BlobSyncOutcome none = BlobSyncOutcome();

  /// References whose objects were fetched, verified, and published locally
  /// during this round.
  final List<BlobReference> fetched;

  /// References that were already published locally — idempotent re-delivery
  /// is a no-op (§4).
  final List<BlobReference> alreadyAvailable;

  /// Valid references whose objects are not available yet: absent on the
  /// peer this round, or not requested. A waiting state, not a failure (§5).
  final List<BlobReference> pending;

  /// References whose delivery failed — corrupt or short bytes, or a
  /// transport/stream read error. The object was NOT published; the peer may
  /// be re-tried on a later round.
  final List<({BlobReference reference, String reason})> rejected;

  /// Malformed blob inline values found inside applied transactions: they
  /// can never name an object and stay reported until the author fixes the
  /// content (§3).
  final List<String> defects;

  int get deliveredCount => fetched.length + alreadyAvailable.length;

  bool get isClean => rejected.isEmpty && defects.isEmpty;
}

/// Fetches referenced objects through a [SyncTransport] into a local
/// [BlobStore], verifying every byte before publication.
class BlobSyncFetcher {
  BlobSyncFetcher({required this.localStore});

  final BlobStore localStore;

  /// For every referenced object (deduplicated by identity): skip when
  /// already published and verified, fetch the exact stored bytes through
  /// the transport when missing, verify size and hash while streaming, and
  /// publish with an atomic rename on success. A missing object is pending;
  /// a failed verification or a read error is rejected with a reason — the
  /// round survives and a later round retries. The transport's and the local
  /// store's sources are never modified or deleted.
  Future<BlobSyncOutcome> fetchMissing(SyncTransport transport, List<BlobReference> references) async {
    final fetched = <BlobReference>[];
    final alreadyAvailable = <BlobReference>[];
    final pending = <BlobReference>[];
    final rejected = <({BlobReference reference, String reason})>[];

    final seen = <String>{};
    for (final reference in references) {
      if (!seen.add(reference.identityKey)) {
        continue;
      }
      if (await localStore.hasObject(reference.hash)) {
        alreadyAvailable.add(reference);
        continue;
      }
      final Stream<List<int>>? bytes = await transport.openBlob(reference.hash);
      if (bytes == null) {
        pending.add(reference);
        continue;
      }
      try {
        final result = await localStore.receive(reference, bytes);
        (result.alreadyExisted ? alreadyAvailable : fetched).add(result.reference);
      } on Exception catch (e) {
        // IO boundary: verification failures (BlobStoreException), transport
        // read errors (FileSystemException), and any other delivery failure
        // are reported per reference with a reason so the round survives
        // and the next round retries. Programmer errors (Error) propagate.
        rejected.add((reference: reference, reason: '$e'));
      }
    }
    return BlobSyncOutcome(
      fetched: List.unmodifiable(fetched),
      alreadyAvailable: List.unmodifiable(alreadyAvailable),
      pending: List.unmodifiable(pending),
      rejected: List.unmodifiable(rejected),
    );
  }
}

/// Resolves the local availability of one reference for readers/UI (§5):
/// a reference is pending until its verified object exists locally.
Future<BlobAvailability> blobAvailability(BlobStore store, BlobReference reference) async =>
    (await store.hasObject(reference.hash)) ? BlobAvailability.available : BlobAvailability.pending;
