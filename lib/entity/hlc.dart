// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:math';

import 'package:noetec/entity/sync_tx/sync_identities.dart';

final class Hlc implements Comparable<Hlc> {
  final int physicalMs;
  final int counter;
  final String deviceId;

  const Hlc({required this.physicalMs, required this.counter, required this.deviceId});

  /// Ticks the local clock. When the counter would exceed `0xffff`, the
  /// timestamp rolls over to `physicalMs + 1, counter: 0` so [toKey] always
  /// stays four-digit hex while remaining strictly after [last].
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

  /// Merges a remote timestamp with the local clock. Like [now], counter
  /// overflow rolls over to `physicalMs + 1, counter: 0`, staying strictly
  /// after both [remote] and [last] with a canonical four-digit hex counter.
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

  /// Parses a canonical HLC key `<physicalMs>-<counter>-<nodeId>`: canonical
  /// decimal Unix milliseconds, a four-digit lowercase-hex counter in
  /// `0..0xffff`, and the first eight lowercase hex digits of the hyphen-free
  /// device UUID. Any deviation throws [FormatException].
  factory Hlc.fromKey(String key) {
    final parts = key.split('-');
    if (parts.length != 3) throw FormatException('Invalid HLC key: $key');
    final physicalMs = parseCanonicalUnsignedInt(parts[0]);
    if (physicalMs == null) throw FormatException('Invalid HLC key (physical time): $key');
    final counterPart = parts[1];
    if (!_canonicalCounterPattern.hasMatch(counterPart)) {
      throw FormatException('Invalid HLC key (counter must be four lowercase hex digits): $key');
    }
    final counter = int.parse(counterPart, radix: 16);
    if (!_canonicalNodeIdPattern.hasMatch(parts[2])) {
      throw FormatException('Invalid HLC key (nodeId must be eight lowercase hex digits): $key');
    }
    return Hlc(physicalMs: physicalMs, counter: counter, deviceId: parts[2]);
  }

  static final RegExp _canonicalCounterPattern = RegExp(r'^[0-9a-f]{4}$');

  static final RegExp _canonicalNodeIdPattern = RegExp(r'^[0-9a-f]{8}$');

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
}
