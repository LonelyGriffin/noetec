// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Blob publication order for one save (docs/contracts/sync-transactions-v3.md
// §12, STORAGE_REDESIGN_PLAN.md §10, §12): the durable writer-state record
// (step 1) already exists when this guard runs; the required objects MUST be
// published (step 2) before the transaction and its seal enter the journal
// (step 3). The already-built writer-state/outbox/WAL order is untouched —
// this coordinator sits between the record and the journal publication and
// refuses to let a referencing transaction outrun its objects. Blobs are
// streamed, verified, and published with an atomic rename; identical content
// deduplicates and a repeated save is idempotent.

import 'package:noetec/entity/page/schema/blob_reference.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/systems/sync_v3_system/blob_store.dart';
import 'package:noetec/systems/sync_v3_system/blob_sync.dart';

/// One blob object that must be durable before the referencing transaction
/// enters the journal. [reference] is the identity announced in the
/// transaction content; [sourcePath] is the local file whose exact bytes
/// must produce that identity.
final class RequiredBlob {
  RequiredBlob({required this.reference, required this.sourcePath});

  final BlobReference reference;

  /// Native path of the source file; read incrementally, never modified.
  final String sourcePath;

  String get identityKey => reference.identityKey;
}

/// At least one required blob could not be published. Carries the full
/// unpublished set; the caller MUST NOT proceed to journal publication (§12)
/// and the save stays recovery pending, not an ordinary success or a silent
/// drop of the attachment.
final class BlobPublicationException implements Exception {
  BlobPublicationException(this.unpublished);

  final List<RequiredBlob> unpublished;

  @override
  String toString() => 'BlobPublicationException: ${unpublished.length} required blob(s) not published: ${unpublished.map((blob) => blob.identityKey).join(', ')}';
}

/// The transaction content carries a blob inline that cannot name an object
/// (malformed hash, unsafe size, type-confused member, unsupported
/// algorithm). Unlike the lenient sync scanner — where a signed remote
/// transaction is applied and the defect only reported — a LOCAL save must
/// never let such a reference reach the journal: it would point at nothing
/// forever. The save is refused before any publication.
final class BlobReferenceDefectException implements Exception {
  BlobReferenceDefectException(this.defects);

  final List<String> defects;

  @override
  String toString() => 'BlobReferenceDefectException: ${defects.length} malformed blob reference(s): ${defects.join('; ')}';
}

/// Publishes the objects a save references before its journal entry.
///
/// WIRING: this guard IS part of the production save path: SyncV3System
/// validates every local save with [requiredOf] (a malformed reference
/// refuses the save before any publication) and publishes [requiredBlobs]
/// between the durable outbox record (sync-transactions-v3 §12 step 1) and
/// the journal append (step 3), so a referencing transaction can never
/// outrun its objects.
class BlobPublicationCoordinator {
  BlobPublicationCoordinator({required this.store});

  final BlobStore store;

  /// The typed blob references a transaction carries in its content changes
  /// — the objects that MUST exist before its journal entry. STRICT unlike
  /// the sync-side [scanBlobReferences]: any malformed blob inline throws
  /// [BlobReferenceDefectException] listing every defect, so a local save
  /// cannot publish a transaction whose attachment names no object.
  static List<BlobReference> requiredOf(SyncTransaction transaction) {
    final references = <BlobReference>[];
    final defects = <String>[];
    for (final entry in scanBlobReferences(transaction)) {
      if (entry.reference != null) {
        references.add(entry.reference!);
      } else {
        defects.add(entry.defect!);
      }
    }
    if (defects.isNotEmpty) {
      throw BlobReferenceDefectException(defects);
    }
    return references;
  }

  /// Publishes every required object (deduplicated by identity). A source
  /// whose bytes verify against a different identity than the staged
  /// reference — the file changed after staging — counts as unpublished:
  /// the honest identity wins and the caller must rebuild the reference.
  /// IO failures (missing/unreadable sources, read errors, filesystem
  /// failures) are normalized into [BlobPublicationException]; the journal
  /// step is the caller's responsibility and MUST NOT run on failure.
  Future<void> publishRequired(List<RequiredBlob> required) async {
    final unpublished = <RequiredBlob>[];
    final seen = <String>{};
    for (final blob in required) {
      if (!seen.add(blob.identityKey)) {
        continue;
      }
      try {
        final result = await store.publishFile(blob.sourcePath, mime: blob.reference.mime, name: blob.reference.name);
        if (result.reference.identityKey != blob.identityKey) {
          unpublished.add(blob);
        }
      } on Exception {
        // IO boundary: any failure to read, hash, or publish the source
        // means the object is not durable; normalize and refuse the journal.
        unpublished.add(blob);
      }
    }
    if (unpublished.isNotEmpty) {
      throw BlobPublicationException(unpublished);
    }
  }

  /// Runs [publishJournal] only after every required blob is durable: blobs
  /// (§12 step 2) always before the journal entry (step 3). The transaction
  /// MUST be validated with [requiredOf] first. When any blob fails,
  /// [publishJournal] never runs and the exception carries what is still
  /// unpublished.
  Future<void> publishAfterBlobs({required List<RequiredBlob> required, required Future<void> Function() publishJournal}) async {
    await publishRequired(required);
    await publishJournal();
  }
}
