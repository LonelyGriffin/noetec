// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Segment seal line codec and Ed25519 signing/verification
// (openspec/reference/sync-transactions-v3.md §8–§9,
// openspec/reference/sync-security-v3.md §4.2).
//
// Stored seal line: the shared canonical JSON codec (service/canonical_json.dart)
// — the same escaping and number model as the rest of the file (§8). The seal
// object is minimal (kind/format/version/signature), so the same logical
// state always serializes to the same stored bytes and deterministic reseal
// reproduces a stored active seal exactly.
//
// Signing input: `UTF8("noetec.segment.v3\0") || exact transaction prefix
// bytes` — the very bytes the content hash is computed over, NOT a
// re-serialization of the seal object and NOT any normalized (NFC) form:
// any change to any covered byte, including inside Unicode user content,
// invalidates the signature. Verification therefore works directly from the
// parsed seal line plus the exact covered prefix bytes; there is no object
// normalization step that could throw or collide.

import 'package:noetec/service/canonical_json.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/service/strict_json.dart';
import 'package:noetec/systems/stream_v3_system/segment_codec.dart';
import 'package:noetec/systems/stream_v3_system/segment_seal.dart';

class SegmentSealCodec {
  const SegmentSealCodec();

  /// The stored members in fixed contract order.
  static const List<String> storedFirstKeys = ['kind', 'format', 'version', 'signature'];

  /// Stored seal line bytes (no trailing LF; the segment codec adds it).
  List<int> encodeLine(SegmentSeal seal) {
    final bytes = canonicalJson.encode(OrderedJsonObject.of(seal.toJson(), firstKeys: storedFirstKeys));
    parseStrictJson(bytes); // defensive reparse, same guarantee as the tx codec
    return bytes;
  }

  /// Parses and validates one seal object (§9). The object MUST carry exactly
  /// the four known members; unknown or duplicated members are rejected
  /// (strict parsing of the minimal envelope).
  SegmentSeal decodeLine(List<int> bytes) {
    final Object? parsed;
    try {
      parsed = canonicalJson.decode(bytes);
    } on StrictJsonException catch (e) {
      throw SegmentFormatException('invalid seal JSON: ${e.message}', e.source, e.offset);
    }
    if (parsed is! Map<String, Object?>) {
      throw SegmentFormatException('seal must be a single JSON object');
    }
    return sealFromObject(parsed);
  }

  /// Validates a parsed seal object map without going through the wire.
  SegmentSeal sealFromObject(Map<String, Object?> root) {
    if (root['kind'] != SegmentSeal.kindName) {
      throw SegmentFormatException('missing or unknown "kind" member (expected "${SegmentSeal.kindName}")');
    }
    if (root['format'] != SegmentSeal.formatName) {
      throw SegmentFormatException('missing or unknown "format" member (expected "${SegmentSeal.formatName}")');
    }
    final version = root['version'];
    if (version is! int || version != SegmentSeal.formatVersion) {
      throw SegmentFormatException('missing or unsupported "version" member (expected integer ${SegmentSeal.formatVersion})');
    }
    const knownMembers = {'kind', 'format', 'version', 'signature'};
    for (final key in root.keys) {
      if (!knownMembers.contains(key)) {
        throw SegmentFormatException('unknown seal member "$key" (the v3 seal carries only kind, format, version, signature)');
      }
    }
    final signature = root['signature'];
    if (signature is! String || signature.isEmpty) {
      throw SegmentFormatException('missing or malformed "signature" member');
    }
    return SegmentSeal(signature: signature);
  }

  /// The exact signing input bytes for [coveredPrefixBytes]:
  /// `UTF8("noetec.segment.v3\0") || prefix bytes` — the same byte string the
  /// segment content hash is computed over.
  List<int> signingInput(List<int> coveredPrefixBytes) => [...segmentContentHashDomain, ...coveredPrefixBytes];

  /// Signs [coveredPrefixBytes] and returns the seal. Ed25519 is
  /// deterministic, so the same exact prefix and key always yield the same
  /// stored seal line.
  Future<SegmentSeal> sign(List<int> coveredPrefixBytes, String privateKeyBase64Url, ICryptoService crypto) async {
    final signature = await crypto.sign(privateKeyBase64Url, signingInput(coveredPrefixBytes));
    return SegmentSeal(signature: signature);
  }

  /// Verifies [sealBytes] (the exact stored seal line) against the exact
  /// [coveredPrefixBytes] under [publicKeyBase64Url]. Returns false for
  /// malformed seals and bad signatures; never throws for a verification
  /// failure.
  Future<bool> verifyLine(List<int> sealBytes, List<int> coveredPrefixBytes, String publicKeyBase64Url, ICryptoService crypto) async {
    final SegmentSeal seal;
    try {
      seal = decodeLine(sealBytes);
    } on SegmentFormatException {
      return false;
    }
    return crypto.verify(publicKeyBase64Url, signingInput(coveredPrefixBytes), seal.signature);
  }
}
