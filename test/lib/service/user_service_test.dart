// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:convert';

import 'package:bip39/bip39.dart' as bip39;
import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/service/user_service.dart';
import 'package:path/path.dart' as p;
import '../../helpers/test_fakes.dart';

void main() {
  late FakeFileSystemService fs;
  late FakeSecureKeyStore keyStore;
  late UserServiceImpl service;

  final vaultRoot = p.join('vault');
  const vaultId = 'vault-1';
  late String identityPath;

  UserServiceImpl buildService(FakeFileSystemService f, FakeSecureKeyStore k) => UserServiceImpl(f, FakeIdService(), CryptoServiceImpl(), k);

  setUp(() {
    fs = FakeFileSystemService();
    keyStore = FakeSecureKeyStore();
    identityPath = p.join(vaultRoot, '.noetec', 'identity.json');
    service = buildService(fs, keyStore);
  });

  group('UserServiceImpl —', () {
    test('createIdentity writes identity.json with only public fields', () async {
      final created = await service.createIdentity(vaultRoot, vaultId);

      expect(fs.files[identityPath], isNotNull);
      final json = jsonDecode(fs.files[identityPath]!) as Map<String, dynamic>;
      // openspec/reference/sync-security-v3.md §5: role/authorization lives in the owner-signed
      // users.json registry; the local identity.json carries no role or other
      // authorization fields.
      expect(json.keys.toSet(), {'userId', 'name', 'publicKey'});
      // No private material on disk.
      expect(json.toString(), isNot(contains('seed')));
      expect(created.identity.publicKey, json['publicKey']);
    });

    test('loadIdentity reads identity.json without authorization fields', () async {
      fs.files[identityPath] = jsonEncode({'userId': 'user-1', 'name': 'No Role', 'publicKey': 'abc123'});

      final loaded = await service.loadIdentity(vaultRoot);
      // openspec/reference/sync-security-v3.md §5/§2: identity.json has no role/authorization
      // Authorization fields are not required when reading local public identity.
      expect(loaded, isNotNull);
      expect(loaded!.name, 'No Role');
      expect(loaded.publicKey, 'abc123');
    });

    test('createIdentity stores seed and private key only in secure storage', () async {
      await service.createIdentity(vaultRoot, vaultId);

      expect(await keyStore.readIdentitySeed(vaultId), isNotNull);
      expect(await keyStore.readIdentityPrivateKey(vaultId), isNotNull);
      // The seed round-trips back to 32 bytes.
      final seedB64 = await keyStore.readIdentitySeed(vaultId);
      expect(seedB64, isNotNull);
      expect(await keyStore.readSeedVaultBinding(seedB64!), vaultId);
      final padded = seedB64.padRight((seedB64.length + 3) ~/ 4 * 4, '=');
      expect(base64Url.decode(padded).length, 32);
    });

    test('createIdentity exposes a 24-word mnemonic that validates', () async {
      final created = await service.createIdentity(vaultRoot, vaultId);
      final words = created.mnemonic.split(' ');
      expect(words.length, 24);
      expect(bip39.validateMnemonic(created.mnemonic), isTrue);
    });

    test('restoreIdentity from the creation mnemonic yields the SAME identity', () async {
      final created = await service.createIdentity(vaultRoot, vaultId);

      // Simulate a fresh device: new file system + new key store.
      final fs2 = FakeFileSystemService();
      final keyStore2 = FakeSecureKeyStore();
      final fresh = buildService(fs2, keyStore2);

      final restored = await fresh.restoreIdentity(vaultRoot, vaultId, created.mnemonic);

      expect(restored.publicKey, created.identity.publicKey);
      expect(fs2.files[identityPath], isNotNull);
      // Secrets were re-derived on the new device.
      expect(await keyStore2.readIdentitySeed(vaultId), isNotNull);
    });

    test('restoreIdentity is deterministic across calls', () async {
      final a = await service.createIdentity(vaultRoot, vaultId);
      final b = await service.restoreIdentity(vaultRoot, vaultId, a.mnemonic);
      expect(b.publicKey, a.identity.publicKey);
    });

    test('restoreIdentity rejects an invalid mnemonic', () async {
      expect(() => service.restoreIdentity(vaultRoot, vaultId, 'not a valid mnemonic at all'), throwsArgumentError);
    });

    test('persistIdentity writes and reads the reverse binding through the typed seed-binding API', () async {
      final tracking = _TrackingSecureKeyStore();
      final service = UserServiceImpl(fs, FakeIdService(), CryptoServiceImpl(), tracking);

      final created = await service.createIdentity(vaultRoot, vaultId);
      expect(tracking.boundSeeds, hasLength(1));
      expect(tracking.legacySeedKeyWrites, 1, reason: 'only the vault-scoped seed slot uses storeIdentitySeed');

      final otherFs = FakeFileSystemService();
      final other = UserServiceImpl(otherFs, FakeIdService(), CryptoServiceImpl(), tracking);
      await expectLater(other.restoreIdentity(p.join('other-vault'), 'vault-2', created.mnemonic), throwsStateError);
      expect(tracking.bindingReads, greaterThan(0));
    });

    group('vault-scoped user keys (no key reuse between vaults) —', () {
      test('restoreIdentity rejects a mnemonic already bound to a different vault', () async {
        final created = await service.createIdentity(vaultRoot, vaultId);

        // A second vault on the SAME device: different root, different vault
        // id, but one shared secure key store (flutter_secure_storage is
        // per-device — the vault-scoped seed binding lives there and is what
        // makes the reuse detectable).
        final otherRoot = p.join('other-vault');
        final otherIdentityPath = p.join(otherRoot, '.noetec', 'identity.json');
        final fs2 = FakeFileSystemService();
        final other = buildService(fs2, keyStore);

        // openspec/reference/sync-security-v3.md §2: each user has one current key per vault, keys
        // MUST NOT be reused between vaults; restoring one mnemonic into
        // another vault must be rejected.
        await expectLater(other.restoreIdentity(otherRoot, 'vault-2', created.mnemonic), throwsA(isA<StateError>()));

        // The rejected restore must leave no identity or secrets behind.
        expect(fs2.files[otherIdentityPath], isNull);
        expect(await keyStore.hasIdentitySeed('vault-2'), isFalse);
        expect(await keyStore.readIdentityPrivateKey('vault-2'), isNull);
      });

      test('restoreIdentity rejects restoring into another vaultId of the same folder', () async {
        final created = await service.createIdentity(vaultRoot, vaultId);

        // openspec/reference/sync-security-v3.md §2: vault-scoped keys — the same mnemonic MUST NOT
        // be restored under a different vault id, even in the same folder.
        await expectLater(service.restoreIdentity(vaultRoot, 'vault-2', created.mnemonic), throwsA(isA<StateError>()));

        expect(await keyStore.hasIdentitySeed('vault-2'), isFalse);
        // The original vault's identity and secrets are untouched.
        expect(fs.files[identityPath], isNotNull);
        expect(await keyStore.hasIdentitySeed(vaultId), isTrue);
      });
    });
  });
}

class _TrackingSecureKeyStore extends InMemorySecureKeyStore {
  final Set<String> boundSeeds = {};
  int legacySeedKeyWrites = 0;
  int bindingReads = 0;

  @override
  Future<void> storeIdentitySeed(String vaultId, String seedBase64Url) async {
    legacySeedKeyWrites++;
    await super.storeIdentitySeed(vaultId, seedBase64Url);
  }

  @override
  Future<void> storeSeedVaultBinding(String seedBase64Url, String vaultId) async {
    boundSeeds.add(seedBase64Url);
    await super.storeSeedVaultBinding(seedBase64Url, vaultId);
  }

  @override
  Future<String?> readSeedVaultBinding(String seedBase64Url) async {
    bindingReads++;
    return super.readSeedVaultBinding(seedBase64Url);
  }
}
