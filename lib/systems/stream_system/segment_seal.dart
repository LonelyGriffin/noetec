// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Sync segment end seal (openspec/reference/sync-transactions.md §9,
// openspec/reference/sync-security.md §4.2): exactly one minimal seal record
// terminates every segment file. The stored seal carries ONLY `kind`,
// `format`, `v`, and the Ed25519 `signature`; the signature is computed
// over the domain-separated EXACT transaction prefix bytes, so stream,
// segment, sequence range, covered length, and content are bound
// cryptographically instead of being restated (and normalized) as seal
// fields. Segment identity comes from the file name, the sequence range and
// content hash from the verified transactions and exact bytes, and the
// active/sealed role from the file name — nothing is duplicated in the seal.

/// Thrown when a seal object violates the current development contract.
class SegmentFormatException extends FormatException {
  SegmentFormatException(super.message, [super.source, super.offset]);
}

/// The minimal logical segment seal (§9). The only legal stored members are
/// the four below, in this order; there is no extension map because the
/// signature binds exact prefix bytes, not a re-serialization of seal fields.
final class SegmentSeal {
  SegmentSeal({required this.signature}) {
    if (signature.isEmpty) {
      throw ArgumentError.value(signature, 'signature', 'must not be empty');
    }
  }

  static const String kindName = 'seal';
  static const String formatName = 'noetec.segment-seal';
  static const String formatMarker = 'dev';

  /// Ed25519 signature over
  /// `UTF8("noetec.segment\0") || exact covered prefix bytes`
  /// (transaction lines with their LF terminators), base64url without
  /// padding (§2).
  final String signature;

  Map<String, Object?> toJson() => {'kind': kindName, 'format': formatName, 'v': formatMarker, 'signature': signature};
}
