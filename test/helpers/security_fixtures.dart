// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

/// Deterministic identifiers shared by the remaining HLC, entity, and user/device
/// tests. No legacy wire-format builders are kept here.
library;

const String _canonicalUuidSource = r'[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}';

final RegExp _streamIdPattern = RegExp('($_canonicalUuidSource)--($_canonicalUuidSource)');

/// Canonical lowercase UUID derived deterministically from [n].
String canonicalUuid(int n) {
  RangeError.checkNotNegative(n, 'n');
  if (n >= 0x100000000) throw RangeError.value(n, 'n', 'canonicalUuid supports numbers below 2^32');
  final head = (n & 0xffffffff).toRadixString(16).padLeft(8, '0');
  final tail = n.toRadixString(16).padLeft(12, '0');
  return '$head-0000-4000-8000-$tail';
}

/// HLC node id: the first eight hexadecimal digits of [deviceUuid].
String hlcNodeId(String deviceUuid) => deviceUuid.replaceAll('-', '').substring(0, 8);

/// HLC key in the shared `<physicalMs>-<counterHex4>-<nodeId>` form.
String hlcKey({required int physicalMs, required int counter, required String deviceUuid}) {
  return '$physicalMs-${counter.toRadixString(16).padLeft(4, '0')}-${hlcNodeId(deviceUuid)}';
}

/// Canonical stream ID `<userId>--<deviceId>`.
String streamId(String userId, String deviceId) => '$userId--$deviceId';

/// Parses a canonical stream ID, returning null for noncanonical input.
({String userId, String deviceId})? parseStreamId(String value) {
  final match = _streamIdPattern.firstMatch(value);
  if (match == null || match.start != 0 || match.end != value.length) return null;
  return (userId: match.group(1)!, deviceId: match.group(2)!);
}
