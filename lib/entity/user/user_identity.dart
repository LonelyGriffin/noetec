// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

/// Local, non-synced user identity (ADR-0007 §1, docs/archive/contracts/sync-security-v2.md §2/§5).
///
/// The identity is an Ed25519 key pair derived deterministically from a 32-byte
/// entropy seed (backed up as a BIP39 mnemonic) and is **vault-scoped**: one
/// current key per vault, never reused between vaults.
///
/// Only **public** fields are serialized here — the entropy seed and the
/// identity private key live solely in flutter_secure_storage (via
/// `ISecureKeyStore`) and MUST NOT be written to the vault. The v2
/// `identity.json` carries `userId`, `name`, and `publicKey` only:
/// role/authorization lives in the owner-signed `users.json` registry (§5),
/// not in the local identity file. A record carrying a `role` member belongs
/// to the retired v1 format and is not a v2 identity record.
final class UserIdentity {
  final String userId;
  final String name;
  final String publicKey;

  const UserIdentity({required this.userId, required this.name, required this.publicKey});

  Map<String, dynamic> toJson() => {'userId': userId, 'name': name, 'publicKey': publicKey};

  factory UserIdentity.fromJson(Map<String, dynamic> json) => UserIdentity(userId: json['userId'] as String, name: json['name'] as String, publicKey: json['publicKey'] as String);
}
