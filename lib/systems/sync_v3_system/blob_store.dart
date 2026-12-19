// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Vault-wide content-addressed blob store (docs/contracts/content-addressed-blobs-v1.md,
// STORAGE_REDESIGN_PLAN.md §10): one immutable object is the complete
// original byte sequence of one file, stored under
// `.sync/blobs/sha256/<prefix>/<fullHash>` where <prefix> is the first two
// lowercase hex characters of the hash. Objects are read and written as
// streams — the whole object is never required in memory — and every
// publication goes through a temp file in the store's own directory plus an
// atomic rename, so a partial or hash-mismatched object never becomes
// visible under its final content-addressed name (§4). Identical bytes
// deduplicate to one object; one different byte is a different object;
// repeated publication is idempotent. There is deliberately no GC: v1
// retains objects indefinitely because historical transactions may still
// reference them (§6).
//
// The shared folder is untrusted, so a file that merely SITS under a
// content-addressed name is not verified by virtue of its path: every
// availability answer (hasObject/open/receive/publication dedup) re-hashes
// the existing bytes incrementally and checks them against the claimed
// identity. A corrupt copy under a valid name is never served and never
// reported available; a delivery of the correct bytes replaces it through
// the same temp + atomic rename, and a wrong delivery leaves the corrupt
// copy untouched for the owner to republish. Nothing here mutates any file
// outside this store.
//
// All paths are built with package:path; [syncRoot] is the only native path.
// A hash is canonical identity and MUST contain no separators, traversal, or
// alternate encodings — objectPathFor rejects all of that before any
// filesystem access (§2).

import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:noetec/entity/page/schema/blob_reference.dart';
import 'package:noetec/systems/sync_v3_system/sync_discovery.dart';
import 'package:path/path.dart' as p;

/// A blob store failure. Publication and delivery either produce a verified
/// object or leave the store exactly as it was.
class BlobStoreException implements Exception {
  BlobStoreException(this.message);

  final String message;

  @override
  String toString() => 'BlobStoreException: $message';
}

/// The delivered bytes did not verify against the required identity: a size
/// or hash mismatch (a truncated/short read included). The temp file is
/// removed and the final content-addressed name stays unpublished (§4).
final class BlobVerificationException extends BlobStoreException {
  BlobVerificationException(super.message);
}

/// The durable result of one publication.
final class BlobPublishResult {
  const BlobPublishResult({required this.reference, required this.path, required this.alreadyExisted});

  /// The verified identity of the published object.
  final BlobReference reference;

  /// Native path of the published object.
  final String path;

  /// True when the verified object already existed: identical content
  /// deduplicates and repeated publication is idempotent (§4).
  final bool alreadyExisted;
}

/// Streaming CAS store rooted at a vault's `.sync` directory.
class BlobStore {
  BlobStore({required this.syncRoot});

  /// Native path of the vault's `.sync` directory.
  final String syncRoot;

  static const String _algorithmDirName = BlobReference.sha256Algorithm;

  /// Native root of the content-addressed namespace (`.sync/blobs/sha256`).
  String get blobsRoot => p.join(syncRoot, syncBlobsDirName, _algorithmDirName);

  int _tempCounter = 0;

  /// The canonical object path for [hash]: `.sync/blobs/sha256/<prefix>/<fullHash>`.
  /// The hash is validated BEFORE any filesystem access: anything but 64
  /// lowercase hex characters (no separators, no traversal, no uppercase) is
  /// rejected (§2).
  String objectPathFor(String hash) {
    if (!isSha256Hex(hash)) {
      throw ArgumentError.value(hash, 'hash', 'must be 64 lowercase hexadecimal characters');
    }
    return p.join(blobsRoot, hash.substring(0, 2), hash);
  }

  /// Whether the verified object exists locally. A file under the
  /// content-addressed name counts ONLY after its bytes re-hash to the
  /// claimed identity — a corrupt or substituted copy answers false (the
  /// shared folder is untrusted). This streams the object; readers that
  /// need the bytes anyway should call [open] and hash what they read.
  Future<bool> hasObject(String hash) async => (await _verifiedExisting(hash)) != null;

  /// A read stream of the object's exact bytes, or null when the object is
  /// absent or its stored bytes fail verification. Callers that serve the
  /// bytes to a security-sensitive consumer MUST still hash what they
  /// actually read: this answers for the file as verified at open time, and
  /// the untrusted shared folder can race a replacement behind this store's
  /// back.
  Future<Stream<List<int>>?> open(String hash) async {
    if ((await _verifiedExisting(hash)) == null) {
      return null;
    }
    return File(objectPathFor(hash)).openRead();
  }

  /// Publishes the exact bytes of [sourcePath] as one object: reads the
  /// source incrementally, computes the SHA-256 while streaming into a temp
  /// file, cross-checks the byte count against the source length so a file
  /// that changes while being read is rejected instead of published under a
  /// stale identity, then publishes with an atomic rename. An existing file
  /// under the target name is trusted only after re-verification; a corrupt
  /// copy is replaced by the verified bytes, never served. The source file
  /// is never modified, moved, or deleted.
  Future<BlobPublishResult> publishFile(String sourcePath, {String? mime, String? name}) async {
    final type = await FileSystemEntity.type(sourcePath);
    if (type != FileSystemEntityType.file) {
      throw BlobStoreException('blob source "$sourcePath" is not a regular file');
    }
    final source = File(sourcePath);
    final expectedLength = await source.length();
    final result = await _publishStream(source.openRead(), expectedLength: expectedLength);
    if (result.alreadyExisted) return result;
    return BlobPublishResult(
      reference: BlobReference(algorithm: result.reference.algorithm, hash: result.reference.hash, size: result.reference.size, mime: mime, name: name),
      path: result.path,
      alreadyExisted: false,
    );
  }

  /// Verifies and publishes a delivered byte stream against [expected] —
  /// the download-side temp/verify/publish boundary (§4). The object becomes
  /// visible only after its size AND hash verify; a short read, a corrupt
  /// delivery, or a mismatched identity rejects the temp file and publishes
  /// nothing, leaving any (corrupt) existing copy untouched. When the
  /// verified object is already stored, the delivery is an idempotent
  /// success and [bytes] is never subscribed to — nothing is drained, the
  /// transport keeps ownership of its stream.
  Future<BlobPublishResult> receive(BlobReference expected, Stream<List<int>> bytes) async {
    final existing = await _verifiedExisting(expected.hash);
    if (existing != null) {
      return BlobPublishResult(reference: expected, path: objectPathFor(expected.hash), alreadyExisted: true);
    }
    return _publishStream(bytes, expected: expected);
  }

  /// Re-hashes the file stored under [hash] incrementally and returns its
  /// verified identity, or null when it is missing, unreadable, not a file,
  /// or its bytes do not produce [hash]. A content-addressed path alone
  /// proves nothing on an untrusted shared folder.
  Future<BlobReference?> _verifiedExisting(String hash) async {
    final path = objectPathFor(hash);
    try {
      if (await FileSystemEntity.type(path) != FileSystemEntityType.file) {
        return null;
      }
      final identity = await _hashAndCount(File(path).openRead());
      if (identity.hash != hash) {
        return null;
      }
      return BlobReference(algorithm: BlobReference.sha256Algorithm, hash: identity.hash, size: identity.size);
    } on FileSystemException {
      return null;
    }
  }

  /// Incremental SHA-256 over [stream]: the object is never buffered whole.
  Future<({String hash, int size})> _hashAndCount(Stream<List<int>> stream) async {
    final digests = <Digest>[];
    final hasher = sha256.startChunkedConversion(_DigestCollector(digests));
    var size = 0;
    await for (final chunk in stream) {
      size += chunk.length;
      hasher.add(chunk);
    }
    hasher.close();
    return (hash: digests.single.toString(), size: size);
  }

  Future<BlobPublishResult> _publishStream(Stream<List<int>> stream, {BlobReference? expected, int? expectedLength}) async {
    await Directory(blobsRoot).create(recursive: true);
    final tempPath = p.join(blobsRoot, '.incoming-$pid-${_tempCounter++}-${DateTime.now().microsecondsSinceEpoch}');
    final temp = File(tempPath);

    final digestCollector = <Digest>[];
    final hasher = sha256.startChunkedConversion(_DigestCollector(digestCollector));
    var size = 0;
    try {
      final sink = temp.openWrite();
      try {
        await for (final chunk in stream) {
          size += chunk.length;
          hasher.add(chunk);
          sink.add(chunk);
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
    } catch (_) {
      _deleteBestEffort(temp);
      rethrow;
    }

    // The bytes are complete on disk under the temp name; from here on every
    // rejection path removes the temp and leaves the final name untouched.
    if (expectedLength != null && size != expectedLength) {
      _deleteBestEffort(temp);
      throw BlobVerificationException('source length changed while reading: started at $expectedLength bytes, streamed $size');
    }
    hasher.close();
    final hash = digestCollector.single.toString();

    if (expected != null) {
      if (size != expected.size) {
        _deleteBestEffort(temp);
        throw BlobVerificationException('size mismatch: reference requires ${expected.size} bytes, received $size (short or padded delivery rejected)');
      }
      if (hash != expected.hash) {
        _deleteBestEffort(temp);
        throw BlobVerificationException('hash mismatch: reference requires ${expected.hash}, received $hash');
      }
    }

    final reference = expected ?? BlobReference(algorithm: BlobReference.sha256Algorithm, hash: hash, size: size);
    final target = objectPathFor(reference.hash);

    final targetType = await FileSystemEntity.type(target);
    if (targetType == FileSystemEntityType.file) {
      // Deduplication is verified, not assumed: only an existing copy whose
      // bytes re-hash to this identity is the same object (§4). A corrupt
      // copy falls through and is replaced by the verified temp below.
      if (await _verifiedExisting(reference.hash) != null) {
        _deleteBestEffort(temp);
        return BlobPublishResult(reference: reference, path: target, alreadyExisted: true);
      }
    } else if (targetType != FileSystemEntityType.notFound) {
      _deleteBestEffort(temp);
      throw BlobStoreException('refusing to publish over a non-file target at "$target"');
    }

    await Directory(p.dirname(target)).create(recursive: true);
    try {
      // Atomic rename, replacing a corrupt copy where the platform supports
      // replace: readers see either the old (corrupt, never served) file or
      // the new verified one — never a torn object.
      await temp.rename(target);
    } catch (_) {
      _deleteBestEffort(temp);
      rethrow;
    }
    return BlobPublishResult(reference: reference, path: target, alreadyExisted: false);
  }

  void _deleteBestEffort(File file) {
    try {
      if (file.existsSync()) file.deleteSync();
    } on FileSystemException {
      // Cleanup is best-effort; a leftover temp under the incoming name is
      // never visible under a content-addressed name and a future explicit
      // retention protocol may sweep it (§6).
    }
  }
}

/// Collects the single digest produced by a chunked SHA-256 conversion.
final class _DigestCollector implements Sink<Digest> {
  _DigestCollector(this._out);

  final List<Digest> _out;

  @override
  void add(Digest data) => _out.add(data);

  @override
  void close() {}
}
