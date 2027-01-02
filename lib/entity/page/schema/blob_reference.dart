// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Typed reference to a content-addressed blob object
// (openspec/reference/content-addressed-blobs.md §1, §3). The reference is
// part of the shared block/inline schema, so materialized pages and sync
// payloads carry the same shape. The logical identity is the ordered
// pair (algorithm, hash); original filename, MIME, and every other
// descriptive member are metadata, never identity. A reference authorizes
// nothing by itself — authorship is bound by the signed transaction that
// carries it.

/// True when [value] is a full 64-character lowercase SHA-256 digest in
/// canonical hexadecimal form.
bool isSha256Hex(String value) => RegExp(r'^[0-9a-f]{64}$').hasMatch(value);

/// One typed blob reference: `algorithm`, `hash`, and `size` are required;
/// `mime` and `name` are descriptive and untrusted until the application
/// applies its own preview/security rules (content-addressed-blobs §3).
final class BlobReference {
  BlobReference({required this.algorithm, required this.hash, required this.size, this.mime, this.name, Map<String, Object?> unknownMembers = const {}})
    : unknownMembers = Map.unmodifiable(unknownMembers) {
    if (algorithm != 'sha256') {
      throw ArgumentError.value(
        algorithm,
        'algorithm',
        'unsupported algorithm: the current development contract is sha256-only and readers MUST NOT infer one from hash length (§7)',
      );
    }
    if (!isSha256Hex(hash)) {
      throw ArgumentError.value(hash, 'hash', 'must be the full 64-character lowercase hexadecimal SHA-256 digest of the exact object bytes (§1)');
    }
    if (size < 0) {
      throw ArgumentError.value(size, 'size', 'must be a non-negative integer: the exact byte length of the original object (§3)');
    }
    final collision = this.unknownMembers.keys.where(knownMembers.contains).toList();
    if (collision.isNotEmpty) {
      throw ArgumentError.value(unknownMembers, 'unknownMembers', 'reuses known reference members as keys: $collision');
    }
  }

  /// Strict parse from a JSON member map (the inline value's fields).
  /// Malformed hashes, unsafe sizes, unsupported algorithms, and
  /// type-confused known members are rejected rather than guessed (§3);
  /// unknown members are preserved verbatim.
  factory BlobReference.fromJson(Map<String, Object?> json) {
    final algorithm = json['algorithm'];
    final hash = json['hash'];
    final size = json['size'];
    if (algorithm is! String) {
      throw ArgumentError.value(algorithm, 'algorithm', 'missing or not a string');
    }
    if (hash is! String) {
      throw ArgumentError.value(hash, 'hash', 'missing or not a string');
    }
    if (size is! int) {
      throw ArgumentError.value(size, 'size', 'missing or not an integer');
    }
    final mime = json['mime'];
    final name = json['name'];
    if (mime != null && mime is! String) {
      throw ArgumentError.value(mime, 'mime', 'must be a string or absent');
    }
    if (name != null && name is! String) {
      throw ArgumentError.value(name, 'name', 'must be a string or absent');
    }
    return BlobReference(
      algorithm: algorithm,
      hash: hash,
      size: size,
      mime: mime as String?,
      name: name as String?,
      unknownMembers: {
        for (final entry in json.entries)
          if (!knownMembers.contains(entry.key)) entry.key: entry.value,
      },
    );
  }

  /// Members owned by the reference schema; descriptive [unknownMembers]
  /// must not reuse them.
  static const Set<String> knownMembers = {'algorithm', 'hash', 'size', 'mime', 'name'};

  /// The only algorithm in the current development contract.
  static const String sha256Algorithm = 'sha256';

  /// Content hash algorithm; the current development contract is `sha256` only.
  final String algorithm;

  /// Full 64-character lowercase hexadecimal digest of the exact object bytes.
  final String hash;

  /// Exact byte length of the original object.
  final int size;

  /// Descriptive media type; untrusted until the application applies its own
  /// rules. Absent stays absent through a read/write cycle.
  final String? mime;

  /// Original filename; descriptive metadata, never identity (§1).
  final String? name;

  /// Unknown reference members, preserved verbatim (§3).
  final Map<String, Object?> unknownMembers;

  /// The logical identity (§1): the ordered pair (algorithm, hash).
  String get identityKey => '$algorithm:$hash';

  Map<String, Object?> toJson() => {'algorithm': algorithm, 'hash': hash, 'size': size, if (mime != null) 'mime': mime, if (name != null) 'name': name, ...unknownMembers};

  @override
  bool operator ==(Object other) => identical(this, other) || (other is BlobReference && other.algorithm == algorithm && other.hash == hash);

  @override
  int get hashCode => Object.hash(algorithm, hash);

  @override
  String toString() => 'BlobReference(algorithm: $algorithm, hash: $hash, size: $size)';
}
