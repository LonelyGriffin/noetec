// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:noetec/entity/hlc.dart';

import 'registry_record.dart';

/// A user entry in the user registry (docs/archive/contracts/sync-security-v2.md §5).
///
/// Wire keys (camelCase, exactly as the spec shows): `userId`, `name`,
/// `publicKey`, `historicalKeys`, `permissions`, `updatedAt`, `removedAt`,
/// `signature`. The per-record signature covers the record **without** its
/// `signature` field (the canonical JSON of [toUnsignedWireMap]) and is
/// produced by the **owner's** user key (§5: the owner signs the whole
/// registry and every user record).
final class UserRecord implements RegistryRecord {
  const UserRecord({
    required this.userId,
    required this.name,
    required this.publicKey,
    this.historicalKeys = const [],
    this.permissions = const [],
    required this.updatedAt,
    required this.removedAt,
    required this.signature,
  });

  /// The user's UUID. Unique within the registry; the record's merge key.
  final String userId;

  /// Display name.
  final String name;

  /// The user's base64url Ed25519 vault-specific public key (§2). For the
  /// owner record this MUST equal the locally trusted owner key (§5).
  final String publicKey;

  /// Public keys previously authorized for this user, each bound to its
  /// accepted history boundaries (§6). The boundary representation is
  /// application-defined; entries are preserved verbatim. Always present on
  /// the wire, even when empty (§5).
  final List<Map<String, dynamic>> historicalKeys;

  /// The user's permitted operations (§5). The permission vocabulary is
  /// defined by the application contract; unknown permissions grant nothing.
  final List<String> permissions;

  /// HLC key of the last change to this record.
  final Hlc updatedAt;

  /// HLC key at which the user was removed, or `null` (a revocation
  /// tombstone, §5). Non-null `removedAt` is a revocation tombstone.
  final Hlc? removedAt;

  /// Base64url Ed25519 signature over [toUnsignedWireMap] by the owner key.
  final String signature;

  bool get isRemoved => removedAt != null;

  /// The HLC used for LWW comparison: a tombstone is ordered by `removedAt`
  /// (the newest stamp), a live record by `updatedAt`.
  @override
  Hlc get changeHlc => removedAt ?? updatedAt;

  /// The record's merge key.
  @override
  String get recordId => userId;

  /// The full v2 wire form of the record (`historicalKeys` and `permissions`
  /// are always emitted, `removedAt` is the JSON token `null` when unset —
  /// nulls are never omitted).
  @override
  Map<String, dynamic> toWireMap() => {
    'userId': userId,
    'name': name,
    'publicKey': publicKey,
    'historicalKeys': historicalKeys,
    'permissions': permissions,
    'updatedAt': updatedAt.toKey(),
    'removedAt': removedAt?.toKey(),
    'signature': signature,
  };

  /// The wire form **without** `signature` — the per-record signing input
  /// (§7.1: `canonicalJson(recordWithoutSignature)`, no document path).
  @override
  Map<String, dynamic> toUnsignedWireMap() {
    final map = toWireMap();
    map.remove('signature');
    return map;
  }

  /// Parses a **v2** wire record; a v1 record is rejected because it lacks
  /// the required `historicalKeys` and `permissions` members. Malformed
  /// `historicalKeys` data is rejected.
  factory UserRecord.fromWireMap(Map<String, dynamic> json) {
    return UserRecord(
      userId: _string(json, 'userId'),
      name: _string(json, 'name'),
      publicKey: _string(json, 'publicKey'),
      historicalKeys: _historicalKeys(json),
      permissions: _permissions(json),
      updatedAt: _hlc(json, 'updatedAt'),
      removedAt: json['removedAt'] is String ? Hlc.fromKey(json['removedAt'] as String) : null,
      signature: _string(json, 'signature'),
    );
  }
}

/// A device entry in a per-user device registry (docs/archive/contracts/sync-security-v2.md §7).
///
/// A device has **no independent authorization key** (§2): the wire record
/// carries only `deviceId`, `name`, `addedAt`, `updatedAt`, `removedAt`,
/// `signature`, and is signed by the owning user's current key. The owning
/// user is identified by the registry **file** (`devices/<userId>.json`),
/// not by a per-record field; a device has no key material and no per-record
/// certificate (§2).
final class DeviceRecord implements RegistryRecord {
  const DeviceRecord({required this.deviceId, required this.name, required this.addedAt, required this.updatedAt, required this.removedAt, required this.signature});

  /// The device's UUID. Unique within the file; the record's merge key.
  final String deviceId;

  /// Display name.
  final String name;

  /// HLC key at which the device was registered.
  final Hlc addedAt;

  /// HLC key of the last change to this record.
  final Hlc updatedAt;

  /// HLC key at which the device was revoked, or `null` (a revocation
  /// tombstone, §7.1).
  final Hlc? removedAt;

  /// Base64url Ed25519 signature over [toUnsignedWireMap] by the owning
  /// user's current key.
  final String signature;

  bool get isRemoved => removedAt != null;

  /// The HLC used for LWW comparison (tombstone by `removedAt`, else
  /// `updatedAt`).
  @override
  Hlc get changeHlc => removedAt ?? updatedAt;

  /// The record's merge key.
  @override
  String get recordId => deviceId;

  /// The full v2 wire form (`removedAt` is the JSON token `null` when unset).
  @override
  Map<String, dynamic> toWireMap() => {
    'deviceId': deviceId,
    'name': name,
    'addedAt': addedAt.toKey(),
    'updatedAt': updatedAt.toKey(),
    'removedAt': removedAt?.toKey(),
    'signature': signature,
  };

  /// The wire form **without** `signature` — the per-record signing input
  /// (§7.1).
  @override
  Map<String, dynamic> toUnsignedWireMap() {
    final map = toWireMap();
    map.remove('signature');
    return map;
  }

  /// Parses a **v2** wire record; a v1 record is rejected because it lacks
  /// the required v2 members.
  factory DeviceRecord.fromWireMap(Map<String, dynamic> json) {
    return DeviceRecord(
      deviceId: _string(json, 'deviceId'),
      name: _string(json, 'name'),
      addedAt: _hlc(json, 'addedAt'),
      updatedAt: _hlc(json, 'updatedAt'),
      removedAt: json['removedAt'] is String ? Hlc.fromKey(json['removedAt'] as String) : null,
      signature: _string(json, 'signature'),
    );
  }
}

/// The user registry: `.sync/users.json` (docs/archive/contracts/sync-security-v2.md §5).
///
/// Whole-file signature by the **owner's** user key over the canonical JSON
/// of the file without its top-level `signature` field, retaining the
/// per-record signatures (§7.1).
final class UserRegistry {
  const UserRegistry({required this.version, required this.revision, required this.parent, required this.ownerUserId, required this.users, required this.signature});

  /// Format version; MUST be `2` (validate()).
  final int version;

  /// HLC key stamping this file version.
  final Hlc revision;

  /// HLC key of the previous revision, or `null` on the initial one (§7.1).
  final Hlc? parent;

  /// The `userId` that administers this registry; the owner record MUST
  /// exist, its `userId` MUST equal this value, and its `publicKey` MUST
  /// equal the locally trusted owner key (§5).
  final String ownerUserId;

  /// The user records (empty is valid).
  final List<UserRecord> users;

  /// Base64url whole-file signature by the owner's user key.
  final String signature;

  /// The registry's file name relative to `.sync/`.
  String get fileKey => 'users.json';

  /// The records keyed by [UserRecord.recordId].
  Map<String, UserRecord> get usersById {
    final map = <String, UserRecord>{};
    for (final user in users) {
      map[user.userId] = user;
    }
    return map;
  }

  Map<String, dynamic> toWireMap() => {
    'version': version,
    'revision': revision.toKey(),
    'parent': parent?.toKey(),
    'owner_user_id': ownerUserId,
    'users': [for (final user in users) user.toWireMap()],
    'signature': signature,
  };

  /// The wire form **without** the top-level `signature` — the whole-file
  /// signing input (§7.1).
  Map<String, dynamic> toUnsignedWireMap() {
    final map = toWireMap();
    map.remove('signature');
    return map;
  }

  /// Returns a copy with the top-level [signature] replaced.
  UserRegistry withFileSignature(String signature) =>
      UserRegistry(version: version, revision: revision, parent: parent, ownerUserId: ownerUserId, users: users, signature: signature);

  factory UserRegistry.fromWireMap(Map<String, dynamic> json) {
    final version = json['version'];
    if (version is! int) {
      throw FormatException('"version" must be an integer, got: $version');
    }
    final usersJson = json['users'];
    if (usersJson is! List) {
      throw const FormatException('"users" must be a list');
    }
    return UserRegistry(
      version: version,
      revision: _hlc(json, 'revision'),
      parent: json['parent'] is String ? Hlc.fromKey(json['parent'] as String) : null,
      ownerUserId: _string(json, 'owner_user_id'),
      users: [for (final entry in usersJson) UserRecord.fromWireMap(_recordMap(entry, 'user record'))],
      signature: _string(json, 'signature'),
    );
  }

  /// Structural validation independent of signatures
  /// (docs/archive/contracts/sync-security-v2.md §5): user ids unique, the owner
  /// record must exist, and the version must be 2. The version is checked
  /// last so that structural problems are reported for what they are rather
  /// than masked by the format-version error.
  void validate() {
    final seen = <String>{};
    UserRecord? ownerRecord;
    for (final user in users) {
      if (!seen.add(user.userId)) {
        throw FormatException('duplicate userId ${user.userId} in users.json');
      }
      if (user.userId == ownerUserId) {
        ownerRecord = user;
      }
    }
    if (ownerRecord == null) {
      throw FormatException('users.json has no record for the owner_user_id $ownerUserId');
    }
    if (version != 2) {
      throw FormatException('unsupported users.json version $version (expected 2)');
    }
  }
}

/// A per-user device registry: `.sync/devices/<userId>.json`
/// (docs/archive/contracts/sync-security-v2.md §7).
///
/// Whole-file signature by the **owning user's** current key over the
/// canonical JSON of the file without its top-level `signature` field. The
/// unique file name makes the registry conflict-free between users; two
/// devices of the same user merge with the same LWW rules as `users.json`.
final class DeviceRegistry {
  const DeviceRegistry({required this.version, required this.revision, required this.parent, required this.userId, required this.devices, required this.signature});

  /// Format version; MUST be `2` (validate()).
  final int version;

  /// HLC key stamping this file version.
  final Hlc revision;

  /// HLC key of the previous revision, or `null` on the initial one (§7.1).
  final Hlc? parent;

  /// The user this file belongs to; MUST equal the `userId` in the file name
  /// (the reading service checks that binding; §7).
  final String userId;

  /// The device records (an empty array is valid, §7).
  final List<DeviceRecord> devices;

  /// Base64url whole-file signature by the owning user's current key.
  final String signature;

  /// The registry's file name relative to `.sync/`.
  String get fileKey => 'devices/$userId.json';

  /// The records keyed by [DeviceRecord.recordId].
  Map<String, DeviceRecord> get devicesById {
    final map = <String, DeviceRecord>{};
    for (final device in devices) {
      map[device.deviceId] = device;
    }
    return map;
  }

  Map<String, dynamic> toWireMap() => {
    'version': version,
    'revision': revision.toKey(),
    'parent': parent?.toKey(),
    'userId': userId,
    'devices': [for (final device in devices) device.toWireMap()],
    'signature': signature,
  };

  /// The wire form **without** the top-level `signature` — the whole-file
  /// signing input (§7.1).
  Map<String, dynamic> toUnsignedWireMap() {
    final map = toWireMap();
    map.remove('signature');
    return map;
  }

  /// Returns a copy with the top-level [signature] replaced.
  DeviceRegistry withFileSignature(String signature) =>
      DeviceRegistry(version: version, revision: revision, parent: parent, userId: userId, devices: devices, signature: signature);

  factory DeviceRegistry.fromWireMap(Map<String, dynamic> json) {
    final version = json['version'];
    if (version is! int) {
      throw FormatException('"version" must be an integer, got: $version');
    }
    final devicesJson = json['devices'];
    if (devicesJson is! List) {
      throw const FormatException('"devices" must be a list');
    }
    return DeviceRegistry(
      version: version,
      revision: _hlc(json, 'revision'),
      parent: json['parent'] is String ? Hlc.fromKey(json['parent'] as String) : null,
      userId: _string(json, 'userId'),
      devices: [for (final entry in devicesJson) DeviceRecord.fromWireMap(_recordMap(entry, 'device record'))],
      signature: _string(json, 'signature'),
    );
  }

  /// Structural validation independent of signatures
  /// (docs/archive/contracts/sync-security-v2.md §7): device IDs unique within the
  /// file and the version must be 2. The version is checked last so that
  /// structural problems are reported for what they are rather than masked
  /// by the format-version error.
  void validate() {
    final seen = <String>{};
    for (final device in devices) {
      if (!seen.add(device.deviceId)) {
        throw FormatException('duplicate deviceId ${device.deviceId} in $fileKey');
      }
    }
    if (version != 2) {
      throw FormatException('unsupported devices registry version $version (expected 2)');
    }
  }
}

String _string(Map<String, dynamic> json, String key) {
  final value = json[key];
  if (value is! String) {
    throw FormatException('missing or invalid "$key" (expected a string)');
  }
  return value;
}

Hlc _hlc(Map<String, dynamic> json, String key) {
  final value = json[key];
  if (value is! String) {
    throw FormatException('missing or invalid "$key" (expected an HLC key string)');
  }
  try {
    return Hlc.fromKey(value);
  } on FormatException catch (e) {
    throw FormatException('invalid "$key": $e');
  }
}

Map<String, dynamic> _recordMap(Object? entry, String what) {
  if (entry is! Map) {
    throw FormatException('each $what must be a JSON object');
  }
  return Map<String, dynamic>.from(entry);
}

/// Parses the required `historicalKeys` member (§5, §6): a list of objects,
/// each binding a base64url `publicKey` to its accepted-history `boundaries`
/// object. The boundary representation is application-defined, so entries
/// are preserved verbatim; only their envelope is validated.
List<Map<String, dynamic>> _historicalKeys(Map<String, dynamic> json) {
  final value = json['historicalKeys'];
  if (value is! List) {
    throw const FormatException('missing or invalid "historicalKeys" (expected a list)');
  }
  return [for (final entry in value) _historicalKeyEntry(entry)];
}

Map<String, dynamic> _historicalKeyEntry(Object? entry) {
  if (entry is! Map) {
    throw const FormatException('each historicalKeys entry must be a JSON object');
  }
  final map = Map<String, dynamic>.from(entry);
  if (map['publicKey'] is! String) {
    throw const FormatException('historicalKeys entry has a missing or invalid "publicKey" (expected a string)');
  }
  if (map['boundaries'] is! Map) {
    throw const FormatException('historicalKeys entry has a missing or invalid "boundaries" (expected an object)');
  }
  return map;
}

/// Parses the required `permissions` member (§5): a list of permission
/// name strings.
List<String> _permissions(Map<String, dynamic> json) {
  final value = json['permissions'];
  if (value is! List) {
    throw const FormatException('missing or invalid "permissions" (expected a list)');
  }
  return [
    for (final entry in value)
      if (entry is String) entry else throw const FormatException('each permissions entry must be a string'),
  ];
}
