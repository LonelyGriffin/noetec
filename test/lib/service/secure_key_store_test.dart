// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/service/secure_key_store.dart';
import 'package:noetec/service/user_service.dart';
import 'package:path/path.dart' as p;

import '../../helpers/test_fakes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  final values = <String, String>{};

  setUp(() {
    values.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      final args = (call.arguments as Map<Object?, Object?>).cast<String, Object?>();
      final key = args['key']! as String;
      switch (call.method) {
        case 'write':
          values[key] = args['value']! as String;
          return null;
        case 'read':
          return values[key];
        case 'containsKey':
          return values.containsKey(key);
        case 'delete':
          values.remove(key);
          return null;
        default:
          throw MissingPluginException(call.method);
      }
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
  });

  group('SecureKeyStoreImpl —', () {
    test('stores the seed→vault binding in a dedicated slot separate from the vault seed slot', () async {
      final store = SecureKeyStoreImpl();
      const vaultId = 'vault-1';
      const seed = 'seed-base64url';

      await store.storeIdentitySeed(vaultId, seed);
      await store.storeSeedVaultBinding(seed, vaultId);

      expect(values['noetec.identity_seed.$vaultId'], seed);
      expect(values['noetec.identity_seed_vault.$seed'], vaultId);
      expect(await store.readSeedVaultBinding(seed), vaultId);

      await store.deleteSeedVaultBinding(seed);
      expect(await store.readSeedVaultBinding(seed), isNull);
      expect(values['noetec.identity_seed.$vaultId'], seed);
    });

    test('readSeedVaultBinding falls back to a legacy seed-keyed binding and prefers the typed slot', () async {
      final store = SecureKeyStoreImpl();
      const seed = 'seed-base64url';

      await store.storeIdentitySeed(seed, 'vault-legacy');
      expect(await store.readSeedVaultBinding(seed), 'vault-legacy');

      await store.storeSeedVaultBinding(seed, 'vault-new');
      expect(await store.readSeedVaultBinding(seed), 'vault-new');
    });

    test('deleteSeedVaultBinding removes both the typed slot and a legacy seed-keyed binding', () async {
      final store = SecureKeyStoreImpl();
      const seed = 'seed-base64url';

      await store.storeIdentitySeed(seed, 'vault-legacy');
      await store.storeSeedVaultBinding(seed, 'vault-new');
      await store.deleteSeedVaultBinding(seed);

      expect(values.containsKey('noetec.identity_seed.$seed'), isFalse);
      expect(values.containsKey('noetec.identity_seed_vault.$seed'), isFalse);
      expect(await store.readSeedVaultBinding(seed), isNull);
    });

    test('storeSeedVaultBinding writes only the vault id to the typed slot', () async {
      final store = SecureKeyStoreImpl();
      await store.storeSeedVaultBinding('seed-base64url', 'vault-1');

      expect(values, {'noetec.identity_seed_vault.seed-base64url': 'vault-1'});
    });

    test('a legacy-only seed→vault binding still rejects cross-vault restoreIdentity', () async {
      final store = SecureKeyStoreImpl();
      final vaultRoot = p.join('vault');
      final service = UserServiceImpl(FakeFileSystemService(), FakeIdService(), CryptoServiceImpl(), store);
      final created = await service.createIdentity(vaultRoot, 'vault-1');
      final seed = (await store.readIdentitySeed('vault-1'))!;

      values.remove('noetec.identity_seed_vault.$seed');
      await store.storeIdentitySeed(seed, 'vault-1');

      final otherFs = FakeFileSystemService();
      final other = UserServiceImpl(otherFs, FakeIdService(), CryptoServiceImpl(), store);
      await expectLater(other.restoreIdentity(p.join('other-vault'), 'vault-2', created.mnemonic), throwsStateError);

      expect(otherFs.files, isEmpty);
      expect(await store.readIdentitySeed('vault-2'), isNull);
      expect(await store.readIdentityPrivateKey('vault-2'), isNull);
    });
  });
}
