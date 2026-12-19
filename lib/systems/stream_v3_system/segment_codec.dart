// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Strict segment reader and verifier (docs/contracts/sync-transactions-v3.md
// §8–§9, STORAGE_REDESIGN_PLAN.md §8). A segment file is UTF-8 JSONL with LF
// endings: one transaction object per line, exactly one minimal seal object
// as the final line, no blank lines, no records after the seal. The seal
// signature is computed over `UTF8("noetec.segment.v3\0") || exact covered
// prefix bytes` — never a re-encoding of parsed objects — so user content is
// authenticated byte-for-byte and never normalized. The codec is ONLY a
// strict parser plus signature verification: stream continuation, growth,
// twins, stale/gap/fork classification all live in the single
// VerifiedStreamReader (verified_stream_reader.dart).
//
// Reader failure model (§9.2, plan §8): an invalid ACTIVE segment is not
// applied and never rolls back previously verified local state; an invalid
// SEALED segment is rejected. The reader never repairs, truncates, or
// deletes the source — it reports a typed rejection with reason and returns
// the caller's durable state untouched.

import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/entity/sync_tx/transaction_codec.dart';
import 'package:noetec/service/canonical_json.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/service/strict_json.dart';
import 'package:noetec/systems/stream_v3_system/segment_seal.dart';
import 'package:noetec/systems/stream_v3_system/segment_seal_codec.dart';

/// Domain separation prefix for the segment content hash and the seal
/// signing input (§9): `UTF8("noetec.segment.v3") || 0x00`.
final List<int> segmentContentHashDomain = [...utf8.encode('noetec.segment.v3'), 0x00];

/// SHA-256 of the domain-separated exact covered prefix (§9).
String segmentContentHash(List<int> coveredPrefixBytes) => sha256.convert([...segmentContentHashDomain, ...coveredPrefixBytes]).toString();

/// SHA-256 hex of a complete segment file. This is a TRANSPORT/revision
/// digest only: it names an exact stored file for watchers and caches and is
/// never a signing input or a stream-head identity (positions identify a
/// head by its verified content hash and sequence range).
String segmentFileHash(List<int> fileBytes) => sha256.convert(fileBytes).toString();

/// Why a segment was rejected. Reported with the source; never silently
/// swallowed, never triggers source repair.
enum SegmentRejectionReason {
  /// Not valid UTF-8 or not strict JSON.
  malformedJson,

  /// CR or other non-LF line structure violation; blank lines; records
  /// after the seal; a torn final line.
  lineStructure,

  /// A transaction line failed strict transaction validation.
  malformedTransaction,

  /// The final line is not a well-formed seal object.
  malformedSeal,

  /// More than one seal-shaped record, or a seal before the final line
  /// (a seal object where a transaction is required).
  sealPlacement,

  /// Transaction or seal stream does not match the expected stream.
  wrongStream,

  /// Transaction sequence numbers are not contiguous, or the segment id in
  /// the request (from the file name) does not match the transactions.
  seqRangeMismatch,

  /// Zero-transaction segments are not accepted (empty segments SHOULD NOT
  /// be published, §9).
  emptySegment,

  /// The seal line is not the canonical serialization of the minimal seal
  /// (key order, escaping, whitespace, or extra members).
  nonCanonicalSeal,

  /// The seal signature does not verify under the expected public key.
  invalidSignature,
}

/// Typed reader rejection (§9.2: failures are reported with source and
/// reason). [lineIndex] is set for line-level failures.
final class SegmentRejection {
  SegmentRejection(this.reason, this.detail, {this.lineIndex});

  final SegmentRejectionReason reason;
  final String detail;
  final int? lineIndex;

  @override
  String toString() => 'segment rejected (${reason.name}): $detail${lineIndex != null ? ' (line ${lineIndex! + 1})' : ''}';
}

/// A fully verified segment: every check of §9.2 passed. [segmentId] and
/// [isSealed] come from the FILE NAME the bytes were read under (they are
/// naming/context, not signed claims); the sequence range and content hash
/// are computed from the verified transactions and exact bytes.
final class VerifiedSegment {
  VerifiedSegment({required this.transactions, required this.seal, required this.segmentId, required this.isSealed, required this.fileBytes, required this.coveredBytes});

  final List<SyncTransaction> transactions;
  final SegmentSeal seal;

  /// Segment identity parsed from the file name (`<segmentId>.active.jsonl`
  /// or `<segmentId>.sealed.jsonl`).
  final String segmentId;

  /// The file's role: `false` = current active file, `true` = immutable
  /// sealed file. The seal bytes are identical for both roles; only the
  /// name (and therefore the durability expectation) differs.
  final bool isSealed;

  /// Exact accepted source bytes.
  final List<int> fileBytes;

  /// Exact number of bytes before the seal record (the covered prefix).
  final int coveredBytes;

  int get firstSeq => transactions.first.seq;
  int get lastSeq => transactions.last.seq;

  /// SHA-256 hex of the domain-separated exact covered prefix — the verified
  /// content identity used by stream-head positions.
  String get contentHash => segmentContentHash(fileBytes.sublist(0, coveredBytes));
}

/// Result of reading one segment file.
sealed class SegmentReadResult {
  const SegmentReadResult();
}

/// The segment verified and may be offered to the VerifiedStreamReader
/// (which applies the stream-level position rules).
final class SegmentReadValid extends SegmentReadResult {
  SegmentReadValid(this.segment);

  final VerifiedSegment segment;
}

/// The segment is rejected; nothing is applied and the source is untouched.
final class SegmentReadInvalid extends SegmentReadResult {
  SegmentReadInvalid(this.rejection);

  final SegmentRejection rejection;
}

/// What the caller knows about the file being read.
final class SegmentReadRequest {
  SegmentReadRequest({required this.streamId, required this.segmentId, required this.publicKeyBase64Url, required this.sealedFile, this.expectedStartSeq});

  /// The stream this file must belong to.
  final StreamId streamId;

  /// The segment identity parsed from the file name.
  final String segmentId;

  /// The user key the seal must verify under.
  final String publicKeyBase64Url;

  /// The file's role: `false` for the current active file, `true` for an
  /// immutable sealed file. Naming context only — the seal binds the exact
  /// bytes either way, and active→sealed finalization does not re-sign.
  final bool sealedFile;

  /// The sequence the first transaction must have; null accepts any start
  /// (bootstrap of a stream the reader has never seen).
  final int? expectedStartSeq;
}

class SegmentCodec {
  const SegmentCodec({SyncTransactionCodec? transactionCodec, SegmentSealCodec? sealCodec})
    : _transactionCodec = transactionCodec ?? const SyncTransactionCodec(),
      _sealCodec = sealCodec ?? const SegmentSealCodec();

  final SyncTransactionCodec _transactionCodec;
  final SegmentSealCodec _sealCodec;

  /// Splits [fileBytes] into LF-terminated lines: returns the byte range of
  /// each line (excluding LF terminators), or the structural rejection.
  /// Rejects CR bytes, blank lines, and a torn final line without LF.
  (List<(int, int)>?, SegmentRejection?) _lineRanges(List<int> fileBytes) {
    for (final byte in fileBytes) {
      if (byte == 0x0D) {
        return (null, SegmentRejection(SegmentRejectionReason.lineStructure, 'CR byte found: segments are LF-only JSONL (§8)'));
      }
    }
    final ranges = <(int, int)>[];
    var start = 0;
    for (var i = 0; i < fileBytes.length; i++) {
      if (fileBytes[i] == 0x0A) {
        if (i == start) {
          return (null, SegmentRejection(SegmentRejectionReason.lineStructure, 'blank line at offset $start'));
        }
        ranges.add((start, i));
        start = i + 1;
      }
    }
    if (start < fileBytes.length) {
      // Torn write: the final line has no LF terminator. A reader MUST NOT
      // apply an unsigned suffix, so this is rejected (§9.1, §9.2).
      return (null, SegmentRejection(SegmentRejectionReason.lineStructure, 'final line has no LF terminator (torn write)', lineIndex: ranges.length));
    }
    if (ranges.isEmpty) {
      return (null, SegmentRejection(SegmentRejectionReason.emptySegment, 'empty segment file'));
    }
    return (ranges, null);
  }

  /// Reads and fully verifies one segment file (§9.2). Never throws for
  /// malformed content; failures are returned as [SegmentReadInvalid].
  Future<SegmentReadResult> readAndVerify(List<int> fileBytes, SegmentReadRequest request, ICryptoService crypto) async {
    final (ranges, structuralRejection) = _lineRanges(fileBytes);
    if (ranges == null) return SegmentReadInvalid(structuralRejection!);
    final sealStart = ranges.last.$1;
    final coveredBytes = sealStart;

    // Transaction lines: strict validation, no partial application (§3).
    final transactions = <SyncTransaction>[];
    for (var line = 0; line < ranges.length - 1; line++) {
      final (start, end) = ranges[line];
      final bytes = fileBytes.sublist(start, end + 1); // include LF
      try {
        transactions.add(_transactionCodec.decode(bytes));
      } on TransactionFormatException catch (e) {
        if (_isSealRecord(bytes)) {
          // A well-formed seal object on a non-final line: the seal must be
          // the single final record (§8).
          return SegmentReadInvalid(
            SegmentRejection(SegmentRejectionReason.sealPlacement, 'seal record on line ${line + 1}; the seal must be the single final line', lineIndex: line),
          );
        }
        return SegmentReadInvalid(SegmentRejection(SegmentRejectionReason.malformedTransaction, 'transaction line ${line + 1}: ${e.message}', lineIndex: line));
      }
    }

    if (transactions.isEmpty) {
      return SegmentReadInvalid(SegmentRejection(SegmentRejectionReason.emptySegment, 'segment contains no transactions'));
    }

    // Sequence contiguity and identity.
    for (var i = 0; i < transactions.length; i++) {
      final tx = transactions[i];
      if (tx.streamId != request.streamId) {
        return SegmentReadInvalid(
          SegmentRejection(SegmentRejectionReason.wrongStream, 'transaction stream ${tx.streamId} does not match expected ${request.streamId}', lineIndex: i),
        );
      }
      final expectedSeq = request.expectedStartSeq != null ? request.expectedStartSeq! + i : (i == 0 ? tx.seq : transactions[i - 1].seq + 1);
      if (tx.seq != expectedSeq) {
        return SegmentReadInvalid(
          SegmentRejection(SegmentRejectionReason.seqRangeMismatch, 'transaction seq ${tx.seq} at position $i, expected $expectedSeq (contiguous ranges, §8)', lineIndex: i),
        );
      }
    }

    // The final line is exactly one minimal seal (§8).
    final sealLine = fileBytes.sublist(ranges.last.$1, ranges.last.$2 + 1);
    final SegmentSeal seal;
    try {
      seal = _sealCodec.decodeLine(sealLine);
    } on SegmentFormatException catch (e) {
      return SegmentReadInvalid(SegmentRejection(SegmentRejectionReason.malformedSeal, 'seal line: ${e.message}', lineIndex: ranges.length - 1));
    }

    // Canonical-form guard: the stored seal line must be byte-identical to
    // the canonical serialization of the minimal seal. Key reordering,
    // alternate escaping, noncanonical whitespace, or extra members fail
    // here even though the signature binds the covered prefix, not the seal
    // line — the v3 contract requires one deterministic stored form.
    if (!_bytesEqual(sealLine.sublist(0, sealLine.length - 1), _sealCodec.encodeLine(seal))) {
      return SegmentReadInvalid(
        SegmentRejection(
          SegmentRejectionReason.nonCanonicalSeal,
          'seal line is not the canonical serialization of the minimal seal (key order, escaping, whitespace, or extra members)',
          lineIndex: ranges.length - 1,
        ),
      );
    }

    // The seal binds the exact covered prefix bytes: signature verification
    // below IS the content-hash check (any change to any covered byte,
    // including inside Unicode user content, changes the signing input).
    final prefix = fileBytes.sublist(0, coveredBytes);
    final sealVerified = await _sealCodec.verifyLine(sealLine, prefix, request.publicKeyBase64Url, crypto);
    if (!sealVerified) {
      return SegmentReadInvalid(SegmentRejection(SegmentRejectionReason.invalidSignature, 'seal signature does not verify under the expected key'));
    }

    return SegmentReadValid(
      VerifiedSegment(
        transactions: transactions,
        seal: seal,
        segmentId: request.segmentId,
        isSealed: request.sealedFile,
        fileBytes: List.unmodifiable(fileBytes),
        coveredBytes: coveredBytes,
      ),
    );
  }

  /// Strictly parses [lineBytes] and reports whether it is a seal record
  /// (`kind == "seal"` in a well-formed JSON object). Detection works on the
  /// parsed value, never on byte prefixes: a valid transaction whose first
  /// unknown key merely starts with "kind" is not misclassified.
  bool _isSealRecord(List<int> lineBytes) {
    final Object? parsed;
    try {
      parsed = canonicalJson.decode(lineBytes);
    } on StrictJsonException {
      return false;
    }
    return parsed is Map<String, Object?> && parsed['kind'] == SegmentSeal.kindName;
  }

  bool _bytesEqual(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}
