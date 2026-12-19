// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:math';

final class Hlc implements Comparable<Hlc> {
  final int physicalMs;
  final int counter;
  final String deviceId;

  const Hlc({required this.physicalMs, required this.counter, required this.deviceId});

  factory Hlc.now(Hlc? last, String deviceId) {
    final wallMs = DateTime.now().millisecondsSinceEpoch;
    final physical = max(wallMs, last?.physicalMs ?? 0);
    int count;
    if (physical == (last?.physicalMs ?? -1)) {
      count = last!.counter + 1;
    } else {
      count = 0;
    }
    if (count > 0xFFFF) {
      return Hlc(physicalMs: physical + 1, counter: 0, deviceId: deviceId);
    }
    return Hlc(physicalMs: physical, counter: count, deviceId: deviceId);
  }

  factory Hlc.receive(Hlc remote, Hlc? last, String deviceId) {
    final wallMs = DateTime.now().millisecondsSinceEpoch;
    final lastMs = last?.physicalMs ?? 0;
    final physical = _max3(wallMs, remote.physicalMs, lastMs);

    int count;
    if (physical == lastMs && physical == remote.physicalMs) {
      count = max(last?.counter ?? 0, remote.counter) + 1;
    } else if (physical == lastMs) {
      count = (last?.counter ?? 0) + 1;
    } else if (physical == remote.physicalMs) {
      count = remote.counter + 1;
    } else {
      count = 0;
    }
    if (count > 0xFFFF) {
      return Hlc(physicalMs: physical + 1, counter: 0, deviceId: deviceId);
    }
    return Hlc(physicalMs: physical, counter: count, deviceId: deviceId);
  }

  String toKey() => '$physicalMs-${counter.toRadixString(16).padLeft(4, '0')}-$deviceId';

  /// Parses a canonical HLC key `<physicalMs>-<counter>-<nodeId>` (§8.1):
  /// decimal Unix milliseconds, a hexadecimal counter, and the eight
  /// lowercase-hex-digit node id — the first eight lowercase hex digits of
  /// the hyphen-free device UUID.
  ///
  /// Strict: any deviation (wrong part count, non-numeric or negative
  /// physical time, non-hex counter, a nodeId that is not exactly eight
  /// lowercase hex digits) throws [FormatException]. The entry's own HLC
  /// always uses this strict factory; only parent pointers may use
  /// [parseRelaxed].
  factory Hlc.fromKey(String key) {
    final parts = key.split('-');
    if (parts.length != 3) throw FormatException('Invalid HLC key: $key');
    final physicalMs = int.tryParse(parts[0]);
    if (physicalMs == null || physicalMs < 0) throw FormatException('Invalid HLC key (physical time): $key');
    final counter = int.tryParse(parts[1], radix: 16);
    if (counter == null) throw FormatException('Invalid HLC key (counter): $key');
    if (!_canonicalNodeIdPattern.hasMatch(parts[2])) {
      throw FormatException('Invalid HLC key (nodeId must be eight lowercase hex digits, sync-security-v2 §8.1): $key');
    }
    return Hlc(physicalMs: physicalMs, counter: counter, deviceId: parts[2]);
  }

  /// §8.1 canonical node id: exactly eight lowercase hex digits.
  static final RegExp _canonicalNodeIdPattern = RegExp(r'^[0-9a-f]{8}$');

  /// Parses a parent-pointer HLC key with a relaxed nodeId. The three-part
  /// shape and numeric fields are still required and malformed values throw
  /// [FormatException]. A non-canonical node label simply matches no canonical
  /// parent edge; the entry's own HLC always uses the strict [Hlc.fromKey].
  static Hlc parseRelaxed(String key) {
    final parts = key.split('-');
    if (parts.length != 3) throw FormatException('Invalid HLC key: $key');
    final physicalMs = int.tryParse(parts[0]);
    if (physicalMs == null) throw FormatException('Invalid HLC key: $key');
    final counter = int.tryParse(parts[1], radix: 16);
    if (counter == null) throw FormatException('Invalid HLC key: $key');
    return Hlc(physicalMs: physicalMs, counter: counter, deviceId: parts[2]);
  }

  @override
  int compareTo(Hlc other) {
    var result = physicalMs.compareTo(other.physicalMs);
    if (result != 0) return result;
    result = counter.compareTo(other.counter);
    if (result != 0) return result;
    return deviceId.compareTo(other.deviceId);
  }

  bool operator <(Hlc other) => compareTo(other) < 0;
  bool operator >(Hlc other) => compareTo(other) > 0;
  bool operator <=(Hlc other) => compareTo(other) <= 0;
  bool operator >=(Hlc other) => compareTo(other) >= 0;

  @override
  bool operator ==(Object other) => identical(this, other) || other is Hlc && physicalMs == other.physicalMs && counter == other.counter && deviceId == other.deviceId;

  @override
  int get hashCode => Object.hash(physicalMs, counter, deviceId);

  @override
  String toString() => toKey();

  static int _max3(int a, int b, int c) => max(a, max(b, c));

  static String truncateDeviceId(String fullUuid) => fullUuid.replaceAll('-', '').substring(0, 8);
}
