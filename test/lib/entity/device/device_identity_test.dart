// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html
import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/device/device_identity.dart';

void main() {
  group('DeviceIdentity —', () {
    test('toJson/fromJson roundtrip carries deviceId and metadata only', () {
      final identity = DeviceIdentity(uuid: 'abc-123', name: 'Desktop', createdAt: DateTime(2026, 6, 1), lastHlc: '1705312200000-0001-a1b2c3d4');

      final json = identity.toJson();

      // openspec/reference/sync-security-v3.md §2: a device has a deviceId and metadata only;
      // devices do not have independent authorization keys, so the serialized
      // form carries no public_key member.
      expect(json.keys.toSet(), {'uuid', 'name', 'created_at', 'last_hlc'});
      expect(json.toString(), isNot(contains('private')));

      final restored = DeviceIdentity.fromJson(json);
      expect(restored.uuid, identity.uuid);
      expect(restored.name, identity.name);
      expect(restored.lastHlc, identity.lastHlc);
    });

    test('fromJson rejects key-bearing device records', () {
      final legacy = <String, dynamic>{
        'uuid': 'abc-123',
        'name': 'Old Device',
        'created_at': DateTime(2026, 6, 1).toIso8601String(),
        'last_hlc': null,
        'public_key': 'legacy-device-key-base64',
      };

      // sync-security-v3 preamble + §2: this format accepts no earlier
      // Devices have metadata only and no independent key material.
      // and must be rejected, not silently accepted.
      expect(() => DeviceIdentity.fromJson(legacy), throwsA(isA<FormatException>()));
    });
  });
}
