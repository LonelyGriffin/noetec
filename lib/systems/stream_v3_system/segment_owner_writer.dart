// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Owner-side segment writer for sync v3 (docs/contracts/sync-transactions-v3.md
// §8–§9, STORAGE_REDESIGN_PLAN.md §8, §12): appending a transaction logically
// replaces the old active seal with the new transaction plus a fresh seal;
// FINALIZATION IS NOT A RE-SIGN — the sealed file carries exactly the same
// bytes and the same signature as the active file for one logical prefix.
// Active→sealed is a publication/rename step only: the immutable file is the
// same content under its sealed name, and the superseded active copy is
// removed. Resealing is deterministic — the same logical state and key
// always produce the same stored bytes.
//
// The writer is pure over bytes: every operation returns the exact file
// content to publish. Durability and atomic publication live behind
// [SegmentPublisher] (temp file + rename on the same filesystem, §9.1) and
// are wired by the persistence layer — this module never touches the
// filesystem itself. After a torn write the owner reconstructs the exact
// transaction bytes from its durable outbox, rehashes, reseals, and
// republishes via [SegmentOwnerWriter.reconstruct].

import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/entity/sync_tx/transaction_codec.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/systems/stream_v3_system/segment_codec.dart';
import 'package:noetec/systems/stream_v3_system/segment_seal_codec.dart';

/// Canonical segment file names within the stream directory (plan §4). The
/// role is naming only: both files hold the same signed bytes for the same
/// logical prefix.
String activeSegmentFileName(String segmentId) => '$segmentId.active.jsonl';

String sealedSegmentFileName(String segmentId) => '$segmentId.sealed.jsonl';

/// One durable outbox record: the exact stored bytes of one transaction,
/// including its LF terminator. The outbox — not the shared file — is the
/// recovery source after a torn write (§9.1): rebuilding from these bytes
// reproduces the exact covered prefix.
final class SegmentOutboxEntry {
  SegmentOutboxEntry({required this.transaction, required List<int> lineBytes}) : lineBytes = List.unmodifiable(lineBytes) {
    if (lineBytes.isEmpty || lineBytes.last != 0x0A) {
      throw ArgumentError.value(lineBytes, 'lineBytes', 'transaction line bytes must include the LF terminator');
    }
  }

  factory SegmentOutboxEntry.encode(SyncTransaction transaction, SyncTransactionCodec codec) =>
      SegmentOutboxEntry(transaction: transaction, lineBytes: [...codec.encode(transaction), 0x0A]);

  final SyncTransaction transaction;
  final List<int> lineBytes;
}

/// Atomic publication of segment bytes. Implementations MUST write to a temp
/// file on the same filesystem and rename over the target so readers never
/// observe a torn file when an old/new guarantee is required (§9.1). Wired by
/// the persistence layer; this system stays filesystem-free.
abstract interface class SegmentPublisher {
  Future<void> publishAtomic(String path, List<int> bytes);
}

/// Builds, appends to, finalizes, and reconstructs one owned segment.
class SegmentOwnerWriter {
  SegmentOwnerWriter({
    required this.streamId,
    required this.segmentId,
    required String privateKeyBase64Url,
    required ICryptoService crypto,
    int? startSeq,
    List<SegmentOutboxEntry>? entries,
    SyncTransactionCodec? transactionCodec,
    SegmentSealCodec? sealCodec,
  }) : _privateKeyBase64Url = privateKeyBase64Url,
       _crypto = crypto,
       _transactionCodec = transactionCodec ?? const SyncTransactionCodec(),
       _sealCodec = sealCodec ?? const SegmentSealCodec(),
       _entries = [...?entries] {
    if (segmentId.isEmpty) {
      throw ArgumentError.value(segmentId, 'segmentId', 'must not be empty');
    }
    if (segmentId.contains('\n') || segmentId.contains('\r')) {
      throw ArgumentError.value(segmentId, 'segmentId', 'must not contain line breaks');
    }
    if (startSeq != null && startSeq < 1) {
      throw ArgumentError.value(startSeq, 'startSeq', 'must be a positive integer');
    }
    var expected = startSeq;
    for (final entry in _entries) {
      final tx = entry.transaction;
      if (tx.streamId != streamId) {
        throw ArgumentError.value(tx.streamId, 'entries', 'transaction stream does not match this segment');
      }
      if (expected != null && tx.seq != expected) {
        throw ArgumentError.value(tx.seq, 'entries', 'expected $expected (contiguous ranges, §8)');
      }
      expected = tx.seq + 1;
    }
    _startSeq = _entries.isEmpty ? startSeq : _entries.first.transaction.seq;
  }

  final StreamId streamId;
  final String segmentId;

  final String _privateKeyBase64Url;
  final ICryptoService _crypto;
  final SyncTransactionCodec _transactionCodec;
  final SegmentSealCodec _sealCodec;
  final List<SegmentOutboxEntry> _entries;

  int? _startSeq;
  bool _finalized = false;

  /// True once [finalize] succeeded: a sealed segment is immutable (§9) and
  /// no further append, reseal, or re-finalization is allowed on this writer.
  bool get isFinalized => _finalized;

  /// Sequence of the first transaction of this segment; null while empty.
  int? get startSeq => _startSeq ?? (_entries.isEmpty ? null : _entries.first.transaction.seq);

  /// Last sequence appended; null while empty.
  int? get lastSeq => _entries.isEmpty ? null : _entries.last.transaction.seq;

  int get transactionCount => _entries.length;

  bool get isEmpty => _entries.isEmpty;

  /// Exact covered prefix bytes (all transaction lines including LFs).
  List<int> get coveredPrefixBytes => [for (final entry in _entries) ...entry.lineBytes];

  int get coveredBytes => coveredPrefixBytes.length;

  String get contentHash => segmentContentHash(coveredPrefixBytes);

  void _validateNext(SyncTransaction transaction) {
    if (_finalized) {
      throw StateError('segment $segmentId is finalized; sealed segments are immutable (§9)');
    }
    if (transaction.streamId != streamId) {
      throw ArgumentError.value(transaction.streamId, 'transaction', 'transaction stream does not match this segment');
    }
    final expected = _entries.isEmpty ? (_startSeq ?? transaction.seq) : _entries.last.transaction.seq + 1;
    if (transaction.seq != expected) {
      throw ArgumentError.value(transaction.seq, 'transaction.seq', 'expected $expected (contiguous ranges, §8)');
    }
  }

  /// Appends [transaction] to the logical segment and returns the exact file
  /// bytes to publish: the old seal is logically replaced by the new
  /// transaction line followed by a fresh seal (§9). Validation and sealing
  /// happen BEFORE any state change, so a rejected transaction or a failed
  /// signing operation leaves the writer exactly as it was.
  Future<List<int>> append(SyncTransaction transaction) async {
    _validateNext(transaction);
    final entry = SegmentOutboxEntry.encode(transaction, _transactionCodec);
    final bytes = await _buildFileBytes([..._entries, entry]);
    _entries.add(entry);
    _startSeq ??= transaction.seq;
    return bytes;
  }

  /// Re-signs the current logical state as-is (deterministic reseal): the
  /// returned bytes are identical to the last [append] output for the same
  /// state and key (§9: the same logical prefix always yields the same
  /// stored bytes and signature). Forbidden after [finalize].
  Future<List<int>> resealActive() {
    _ensureActive();
    return _buildFileBytes(_entries);
  }

  /// Finalizes the segment: returns EXACTLY the same bytes (and signature)
  /// as [resealActive] for the same logical prefix — finalization is not a
  /// re-sign and not a fork, only the writer-side mark that the content is
  /// now published under its sealed name. Idempotent state-wise only in that
  /// a repeated call is rejected: the sealed segment never changes.
  Future<List<int>> finalize() async {
    _ensureActive();
    final bytes = await _buildFileBytes(_entries);
    _finalized = true;
    return bytes;
  }

  void _ensureActive() {
    if (_finalized) {
      throw StateError('segment $segmentId is finalized; sealed segments are immutable (§9)');
    }
    if (_entries.isEmpty) {
      throw StateError('an empty segment MUST NOT be published (§9)');
    }
  }

  Future<List<int>> _buildFileBytes(List<SegmentOutboxEntry> entries) async {
    final prefix = [for (final entry in entries) ...entry.lineBytes];
    final seal = await _sealCodec.sign(prefix, _privateKeyBase64Url, _crypto);
    return [...prefix, ..._sealCodec.encodeLine(seal), 0x0A];
  }

  /// Rebuilds the writer from a durable outbox after a torn write or a lost
  /// active file (§9.1). The outbox carries the exact stored line bytes, so
  /// the rebuilt prefix is byte-identical to what was published before the
  /// failure; [resealActive]/[finalize] then reproduce the publication
  /// exactly.
  static SegmentOwnerWriter reconstruct({
    required StreamId streamId,
    required String segmentId,
    required String privateKeyBase64Url,
    required ICryptoService crypto,
    required List<SegmentOutboxEntry> outbox,
  }) {
    return SegmentOwnerWriter(streamId: streamId, segmentId: segmentId, privateKeyBase64Url: privateKeyBase64Url, crypto: crypto, entries: outbox);
  }
}
