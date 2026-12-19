// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

/// The local device record (`.noetec/device.json`).
///
/// A device has a `deviceId` and metadata only (docs/archive/contracts/sync-security-v2.md
/// §2): devices do not have independent authorization keys, so the serialized
/// form carries no `public_key` member and [fromJson] rejects any record that
/// does. A physical device used by several users has a separate device ID for
/// each user.
final class DeviceIdentity {
  final String uuid;
  final String name;
  final DateTime createdAt;
  final String? lastHlc;

  const DeviceIdentity({required this.uuid, required this.name, required this.createdAt, required this.lastHlc});

  String get truncatedDeviceId => uuid.replaceAll('-', '').substring(0, 8);

  DeviceIdentity withLastHlc(String hlcKey) => DeviceIdentity(uuid: uuid, name: name, createdAt: createdAt, lastHlc: hlcKey);

  DeviceIdentity withName(String newName) => DeviceIdentity(uuid: uuid, name: newName, createdAt: createdAt, lastHlc: lastHlc);

  Map<String, dynamic> toJson() => {'uuid': uuid, 'name': name, 'created_at': createdAt.toIso8601String(), 'last_hlc': lastHlc};

  /// Parses a **v2** device record (deviceId and metadata only). A record
  /// carrying key material (`public_key`) belongs to the retired v1 format,
  /// which is not accepted (sync-security-v2 preamble: no earlier format).
  factory DeviceIdentity.fromJson(Map<String, dynamic> json) {
    if (json['public_key'] != null) {
      throw const FormatException('device record carries "public_key"; devices have no independent authorization keys (sync-security-v2 §2)');
    }
    return DeviceIdentity(
      uuid: json['uuid'] as String,
      name: json['name'] as String,
      createdAt: DateTime.parse(json['created_at'] as String),
      lastHlc: json['last_hlc'] as String?,
    );
  }
}
