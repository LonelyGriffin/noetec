// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Vault-wide sync v3 identities (openspec/reference/sync-transactions-v3.md §2):
// a stream ID is the canonical `<userId>--<deviceId>` pair, a transaction ID
// is `(streamId, seq)`, and a value version is `(transactionId, changeIndex)`.
// Each identity has exactly one canonical string form used on the wire.

/// Thrown when an identity string is malformed
/// (openspec/reference/sync-transactions-v3.md §2, §3).
class SyncIdentityException extends FormatException {
  SyncIdentityException(super.message, [super.source, super.offset]);
}

/// The canonical pair `<userId>--<deviceId>` identifying one writer stream.
/// Both parts are canonical lowercase UUIDs (openspec/reference/sync-security-v3.md §2) — the
/// single accepted wire and path form, so the stream string is injective
/// and always safe as a file/directory name.
final class StreamId implements Comparable<StreamId> {
  factory StreamId(String userId, String deviceId) {
    _validatePart(userId, 'userId');
    _validatePart(deviceId, 'deviceId');
    return StreamId._(userId, deviceId);
  }

  factory StreamId.parse(String canonical) {
    final separator = canonical.indexOf('--');
    if (separator <= 0 || separator + 2 >= canonical.length) {
      throw SyncIdentityException('malformed stream ID (expected "<userId>--<deviceId>"): $canonical');
    }
    try {
      return StreamId(canonical.substring(0, separator), canonical.substring(separator + 2));
    } on SyncIdentityException catch (e) {
      throw SyncIdentityException('malformed stream ID: ${e.message}', canonical);
    }
  }

  const StreamId._(this.userId, this.deviceId);

  final String userId;
  final String deviceId;

  /// The single canonical wire form.
  String get canonical => '$userId--$deviceId';

  static final RegExp _canonicalUuid = RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$');

  static void _validatePart(String part, String name) {
    if (part.isEmpty) {
      throw SyncIdentityException('$name must not be empty');
    }
    // User and device IDs are canonical lowercase UUIDs (sync-security-v3
    // §2). Strictness here is load-bearing: identity parts become file and
    // directory names in `.sync`, and injectivity of the canonical stream
    // string depends on both parts having exactly one form. The fixed
    // 8-4-4-4-12 hex shape is also what makes every part safe as a native
    // file name (no separators, drive letters, or control characters).
    if (!_canonicalUuid.hasMatch(part)) {
      throw SyncIdentityException('$name must be a canonical lowercase UUID (8-4-4-4-12 lowercase hex): $part');
    }
  }

  @override
  int compareTo(StreamId other) => canonical.compareTo(other.canonical);

  @override
  bool operator ==(Object other) => other is StreamId && other.canonical == canonical;

  @override
  int get hashCode => canonical.hashCode;

  @override
  String toString() => canonical;
}

/// A transaction identity: `(streamId, seq)` with `seq` a positive integer
/// unique within the stream (§2).
final class TransactionId implements Comparable<TransactionId> {
  factory TransactionId(StreamId streamId, int seq) {
    if (seq < 1) {
      throw SyncIdentityException('seq must be a positive integer: $seq');
    }
    return TransactionId._(streamId, seq);
  }

  factory TransactionId.parse(String canonical) {
    final separator = canonical.lastIndexOf('#');
    if (separator <= 0 || separator + 1 >= canonical.length) {
      throw SyncIdentityException('malformed transaction ID (expected "<streamId>#<seq>"): $canonical');
    }
    final seq = parseCanonicalPositiveInt(canonical.substring(separator + 1));
    if (seq == null) {
      throw SyncIdentityException('malformed transaction ID (seq must be a canonical positive integer): $canonical');
    }
    return TransactionId(StreamId.parse(canonical.substring(0, separator)), seq);
  }

  const TransactionId._(this.streamId, this.seq);

  final StreamId streamId;
  final int seq;

  String get canonical => '${streamId.canonical}#$seq';

  @override
  int compareTo(TransactionId other) {
    final byStream = streamId.compareTo(other.streamId);
    if (byStream != 0) return byStream;
    return seq.compareTo(other.seq);
  }

  @override
  bool operator ==(Object other) => other is TransactionId && other.seq == seq && other.streamId == streamId;

  @override
  int get hashCode => Object.hash(streamId, seq);

  @override
  String toString() => canonical;
}

/// Canonical unsigned decimal integer without a sign, whitespace, or leading
/// zeros (zero itself is `0`). Shared by wire identities and HLC keys so
/// non-canonical spellings such as `+1`, `01`, `0x10`, or `-0` never parse.
int? parseCanonicalUnsignedInt(String text) {
  if (text.isEmpty) return null;
  if (text == '0') return 0;
  return parseCanonicalPositiveInt(text);
}

/// Canonical positive decimal integer (`[1-9][0-9]*` within [int] range).
int? parseCanonicalPositiveInt(String text) {
  if (text.isEmpty || text.codeUnitAt(0) < 0x31 || text.codeUnitAt(0) > 0x39) return null;
  for (var i = 1; i < text.length; i++) {
    final unit = text.codeUnitAt(i);
    if (unit < 0x30 || unit > 0x39) return null;
  }
  return int.tryParse(text);
}

/// A value version identity: `(transactionId, changeIndex)` where
/// `changeIndex` is the position of the change inside the transaction's
/// `changes` array, starting at 0 (§2).
final class ValueVersionId implements Comparable<ValueVersionId> {
  factory ValueVersionId(TransactionId transactionId, int changeIndex) {
    if (changeIndex < 0) {
      throw SyncIdentityException('changeIndex must not be negative: $changeIndex');
    }
    return ValueVersionId._(transactionId, changeIndex);
  }

  factory ValueVersionId.parse(String canonical) {
    final separator = canonical.lastIndexOf('/');
    if (separator <= 0 || separator + 1 >= canonical.length) {
      throw SyncIdentityException('malformed value version ID (expected "<transactionId>/<changeIndex>"): $canonical');
    }
    final changeIndex = parseCanonicalUnsignedInt(canonical.substring(separator + 1));
    if (changeIndex == null) {
      throw SyncIdentityException('malformed value version ID (changeIndex must be a canonical non-negative integer): $canonical');
    }
    return ValueVersionId(TransactionId.parse(canonical.substring(0, separator)), changeIndex);
  }

  const ValueVersionId._(this.transactionId, this.changeIndex);

  final TransactionId transactionId;
  final int changeIndex;

  String get canonical => '${transactionId.canonical}/$changeIndex';

  @override
  int compareTo(ValueVersionId other) {
    final byTx = transactionId.compareTo(other.transactionId);
    if (byTx != 0) return byTx;
    return changeIndex.compareTo(other.changeIndex);
  }

  @override
  bool operator ==(Object other) => other is ValueVersionId && other.changeIndex == changeIndex && other.transactionId == transactionId;

  @override
  int get hashCode => Object.hash(transactionId, changeIndex);

  @override
  String toString() => canonical;
}
