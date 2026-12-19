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
      // §8.1: `<physicalMs>-<counter>-<nodeId>`, counter is lowercase hex padded
      // to at least four digits, nodeId is the first eight hex digits of the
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

      test('counter above 0xFFFF is not truncated', () {
        final wide = Hlc(physicalMs: 1, counter: 0x12345, deviceId: nodeId);

        expect(wide.toKey(), '1-12345-$nodeId');
        expect(wide.toKey(), hlcKey(physicalMs: 1, counter: 0x12345, deviceUuid: deviceUuid));
        expect(Hlc.fromKey(wide.toKey()).counter, 0x12345);
      });

      test('fromKey() accepts keys produced by the fixture builder', () {
        for (final physicalMs in <int>[0, 1, 1756293123456]) {
          for (final counter in <int>[0, 1, 0x0F, 0xFFFF, 0x12345]) {
            final key = hlcKey(physicalMs: physicalMs, counter: counter, deviceUuid: deviceUuid);
            final hlc = Hlc.fromKey(key);

            expect(hlc.physicalMs, physicalMs);
            expect(hlc.counter, counter);
            expect(hlc.deviceId, nodeId);
            expect(hlc.toKey(), key);
          }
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
