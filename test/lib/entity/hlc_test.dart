// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html
import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/hlc.dart';

import '../../helpers/security_fixtures.dart';

void main() {
  group('Hlc —', () {
    test('now() creates HLC with current wall time', () {
      final before = DateTime.now().millisecondsSinceEpoch;
      final hlc = Hlc.now(null, 'dev1');
      final after = DateTime.now().millisecondsSinceEpoch;

      expect(hlc.physicalMs, greaterThanOrEqualTo(before));
      expect(hlc.physicalMs, lessThanOrEqualTo(after));
      expect(hlc.counter, 0);
      expect(hlc.deviceId, 'dev1');
    });

    test('now() increments counter when physicalMs matches last', () {
      final first = Hlc.now(null, 'dev1');
      final second = Hlc.now(first, 'dev1');

      expect(second, greaterThan(first));
      if (second.physicalMs == first.physicalMs) {
        expect(second.counter, first.counter + 1);
      }
    });

    test('receive() result is greater than both remote and last', () {
      final localLast = Hlc.now(null, 'dev1');
      final remote = Hlc(physicalMs: localLast.physicalMs + 1000, counter: 5, deviceId: 'dev2');
      final received = Hlc.receive(remote, localLast, 'dev1');

      expect(received, greaterThan(remote));
      expect(received, greaterThan(localLast));
      expect(received.deviceId, 'dev1');
    });

    group('counter overflow (0xffff → physicalMs + 1, counter 0) —', () {
      const nodeId = 'a1b2c3d4';

      void expectCanonicalRoundtrip(Hlc hlc) {
        expect(hlc.counter, inInclusiveRange(0, 0xFFFF));
        final key = hlc.toKey();
        expect(key.split('-')[1], matches(RegExp(r'^[0-9a-f]{4}$')));
        expect(Hlc.fromKey(key), hlc);
      }

      test('now() rolls over a saturated future timestamp and keeps ticking uniquely', () {
        final wallMs = DateTime.now().millisecondsSinceEpoch;
        final last = Hlc(physicalMs: wallMs + 60000, counter: 0xFFFF, deviceId: nodeId);

        final rolled = Hlc.now(last, nodeId);
        expect(rolled.physicalMs, last.physicalMs + 1);
        expect(rolled.counter, 0);
        expect(rolled, greaterThan(last));
        expectCanonicalRoundtrip(rolled);

        final next = Hlc.now(rolled, nodeId);
        final afterNext = Hlc.now(next, nodeId);
        expect(next, Hlc(physicalMs: rolled.physicalMs, counter: 1, deviceId: nodeId));
        expect(afterNext, Hlc(physicalMs: rolled.physicalMs, counter: 2, deviceId: nodeId));
        expect({last.toKey(), rolled.toKey(), next.toKey(), afterNext.toKey()}, hasLength(4));
        expectCanonicalRoundtrip(next);
      });

      test('receive() rolls over when the remote counter is saturated', () {
        final baseMs = DateTime.now().millisecondsSinceEpoch + 60000;
        final last = Hlc(physicalMs: baseMs, counter: 7, deviceId: nodeId);
        final remote = Hlc(physicalMs: baseMs, counter: 0xFFFF, deviceId: 'b2c3d4e5');

        final received = Hlc.receive(remote, last, nodeId);
        expect(received.physicalMs, baseMs + 1);
        expect(received.counter, 0);
        expect(received, greaterThan(last));
        expect(received, greaterThan(remote));
        expectCanonicalRoundtrip(received);
      });

      test('receive() rolls over when the local counter is saturated', () {
        final baseMs = DateTime.now().millisecondsSinceEpoch + 60000;
        final last = Hlc(physicalMs: baseMs, counter: 0xFFFF, deviceId: nodeId);
        final remote = Hlc(physicalMs: baseMs - 1000, counter: 0xFFFF, deviceId: 'b2c3d4e5');

        final received = Hlc.receive(remote, last, nodeId);
        expect(received.physicalMs, baseMs + 1);
        expect(received.counter, 0);
        expect(received, greaterThan(last));
        expect(received, greaterThan(remote));
        expectCanonicalRoundtrip(received);
      });

      test('receive() rolls over when both clocks share physicalMs at 0xffff', () {
        final baseMs = DateTime.now().millisecondsSinceEpoch + 60000;
        final last = Hlc(physicalMs: baseMs, counter: 0xFFFE, deviceId: nodeId);
        final remote = Hlc(physicalMs: baseMs, counter: 0xFFFF, deviceId: 'b2c3d4e5');

        final received = Hlc.receive(remote, last, nodeId);
        expect(received.physicalMs, baseMs + 1);
        expect(received.counter, 0);
        expect(received, greaterThan(last));
        expect(received, greaterThan(remote));
        expectCanonicalRoundtrip(received);
      });
    });

    test('toKey/fromKey roundtrip', () {
      const hlc = Hlc(physicalMs: 1705312200000, counter: 42, deviceId: 'a1b2c3d4');
      final key = hlc.toKey();
      final restored = Hlc.fromKey(key);

      expect(restored, equals(hlc));
    });

    test('compareTo orders by physicalMs, then counter, then deviceId', () {
      const a = Hlc(physicalMs: 100, counter: 0, deviceId: 'aaa');
      const b = Hlc(physicalMs: 100, counter: 1, deviceId: 'aaa');
      const c = Hlc(physicalMs: 101, counter: 0, deviceId: 'aaa');
      const d = Hlc(physicalMs: 100, counter: 0, deviceId: 'bbb');

      expect(a.compareTo(b), lessThan(0));
      expect(a.compareTo(c), lessThan(0));
      expect(a.compareTo(d), lessThan(0));
    });

    test('fromKey throws on malformed key', () {
      expect(() => Hlc.fromKey('bad'), throwsFormatException);
      expect(() => Hlc.fromKey('a-b'), throwsFormatException);
    });

    group('key format (HLC identity) —', () {
      // Canonical key: `<physicalMs>-<counter>-<nodeId>`; counter is four
      // lowercase hex digits, nodeId is the first eight hex digits of the
      // hyphen-free device UUID.
      late String deviceUuid;
      late String nodeId;

      setUp(() {
        deviceUuid = canonicalUuid(0x7c9d2e1a);
        nodeId = hlcNodeId(deviceUuid);
      });

      test('toKey() matches the fixture key and the documented shape', () {
        const physicalMs = 1756293123456;
        final hlc = Hlc(physicalMs: physicalMs, counter: 1, deviceId: nodeId);

        expect(nodeId, hasLength(8));
        expect(hlc.toKey(), '1756293123456-0001-$nodeId');
        expect(hlc.toKey(), hlcKey(physicalMs: physicalMs, counter: 1, deviceUuid: deviceUuid));
        expect(hlc.toKey().split('-'), hasLength(3));
      });

      test('counter is lowercase hex padded to four digits', () {
        expect(Hlc(physicalMs: 1, counter: 0, deviceId: nodeId).toKey(), '1-0000-$nodeId');
        expect(Hlc(physicalMs: 1, counter: 0x0F, deviceId: nodeId).toKey(), '1-000f-$nodeId');
        expect(Hlc(physicalMs: 1, counter: 0xFFFF, deviceId: nodeId).toKey(), '1-ffff-$nodeId');
      });

      test('boundary counters 0x0000 and 0xFFFF round-trip exactly', () {
        for (final counter in <int>[0x0000, 0xFFFF]) {
          final hlc = Hlc(physicalMs: 1756293123456, counter: counter, deviceId: nodeId);
          expect(Hlc.fromKey(hlc.toKey()), hlc);
        }
      });

      test('fromKey() rejects a counter above 0xFFFF as non-canonical', () {
        final wide = Hlc(physicalMs: 1, counter: 0x12345, deviceId: nodeId);

        expect(wide.toKey(), '1-12345-$nodeId');
        expect(wide.toKey(), hlcKey(physicalMs: 1, counter: 0x12345, deviceUuid: deviceUuid));
        expect(() => Hlc.fromKey(wide.toKey()), throwsFormatException);
      });

      test('fromKey() accepts canonical keys produced by the fixture builder', () {
        for (final physicalMs in <int>[0, 1, 1756293123456]) {
          for (final counter in <int>[0, 1, 0x0F, 0xFFFF]) {
            final key = hlcKey(physicalMs: physicalMs, counter: counter, deviceUuid: deviceUuid);
            final hlc = Hlc.fromKey(key);

            expect(hlc.physicalMs, physicalMs);
            expect(hlc.counter, counter);
            expect(hlc.deviceId, nodeId);
            expect(hlc.toKey(), key);
          }
        }
      });

      test('fromKey() rejects signed, zero-padded, hex-prefixed, negative, and uppercase numeric fields', () {
        for (final badKey in [
          '+1-0000-$nodeId',
          '01-0000-$nodeId',
          '-1-0000-$nodeId',
          '1-+1-$nodeId',
          '1--1-$nodeId',
          '1-0x0001-$nodeId',
          '1-00000-$nodeId',
          '1-10000-$nodeId',
          '1-000A-$nodeId',
        ]) {
          expect(() => Hlc.fromKey(badKey), throwsFormatException, reason: badKey);
        }
      });
    });

    group('key parser strictness (HLC identity) —', () {
      late String nodeId;

      setUp(() {
        nodeId = hlcNodeId(canonicalUuid(0x7c9d2e1a));
      });

      // §8.1 fixes nodeId as exactly the first eight hex digits of the
      // hyphen-free device UUID: lowercase, exactly eight characters, hex only.

      test('rejects a nodeId that is not eight hex digits', () {
        expect(() => Hlc.fromKey('100-0000-dev1'), throwsFormatException);
      });

      test('rejects an uppercase nodeId', () {
        expect(() => Hlc.fromKey('100-0000-${nodeId.toUpperCase()}'), throwsFormatException);
      });

      test('rejects a nodeId of the wrong length', () {
        expect(() => Hlc.fromKey('100-0000-${nodeId.substring(0, 7)}'), throwsFormatException);
        expect(() => Hlc.fromKey('100-0000-${nodeId}0'), throwsFormatException);
      });

      test('rejects a nodeId containing non-hex characters', () {
        expect(() => Hlc.fromKey('100-0000-${nodeId.substring(0, 7)}z'), throwsFormatException);
      });

      test('rejects an empty nodeId', () {
        expect(() => Hlc.fromKey('100-0000-'), throwsFormatException);
      });

      test('rejects an empty key outright', () {
        expect(() => Hlc.fromKey(''), throwsFormatException);
      });
    });
  });
}
