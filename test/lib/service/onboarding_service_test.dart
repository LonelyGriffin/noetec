// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/service/canonical_json.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/service/invitation_store.dart';
import 'package:noetec/service/onboarding_service.dart';
import 'package:noetec/service/trust_store.dart';
import 'package:path/path.dart' as p;

import '../../helpers/user_device_harness.dart';

void main() {
  tearDown(disposeUserDeviceHarnesses);

  group('OnboardingServiceImpl — invitation canonical JSON —', () {
    test('createInvitation encodes the payload as canonical JSON', () async {
      final (h, _) = await buildOnboardedHarness();

      final invitation = await h.onboarding.createInvitation(participantName: 'Alice\n"Quote"');

      final bytes = base64UrlDecode(invitation.payload);
      final decoded = jsonDecode(utf8.decode(bytes));
      expect(bytes, canonicalJson.encode(decoded));
    });

    test('full invitation → join → confirm roundtrip keeps canonical payloads', () async {
      final (owner, ownerResult) = await buildOnboardedHarness();
      final invitation = await owner.onboarding.createInvitation(participantName: 'Alice');

      final participant = await buildUserDeviceHarness();
      final join = await participant.onboarding.joinFromInvitation(payload: invitation.payload, userName: 'Alice');

      final requestBytes = base64UrlDecode(join.requestPayload);
      expect(requestBytes, canonicalJson.encode(jsonDecode(utf8.decode(requestBytes))));
      expect((await participant.trustStore.pinnedKeys(participant.vault.currentVault.value!.rootPath))[kVaultOwnerKeyId], ownerResult.owner.publicKey);

      final confirmed = await owner.onboarding.confirmInvitation(requestPayload: join.requestPayload);
      final record = confirmed.users.singleWhere((u) => u.userId == join.identity.userId);
      expect(record.permissions, contains('write'));
      expect((await owner.onboarding.listInvitations()).single.status, InvitationStatus.used);
    });

    test('joinFromInvitation rejects a noncanonical insertion-order payload even when its canonical signing input is valid', () async {
      final (owner, ownerResult) = await buildOnboardedHarness();
      final unsigned = <String, dynamic>{
        'v': 'dev',
        'vault': owner.vault.currentVault.value!.id,
        'inv': 'foreign-inv',
        'sec': base64UrlEncodeNoPad(List<int>.generate(32, (i) => i)),
        'pn': 'Alice',
        'ou': ownerResult.owner.userId,
        'ok': ownerResult.owner.publicKey,
      };
      final privateKey = await owner.userService.identityPrivateKeyFor(owner.vault.currentVault.value!.id, ownerResult.owner.userId);
      final signature = await CryptoServiceImpl().sign(privateKey, canonicalJson.encode(unsigned));
      final noncanonical = <String, dynamic>{'sig': signature, for (final entry in unsigned.entries.toList().reversed) entry.key: entry.value};
      final noncanonicalPayload = base64UrlEncodeNoPad(utf8.encode(jsonEncode(noncanonical)));

      final participant = await buildUserDeviceHarness();
      await expectLater(participant.onboarding.joinFromInvitation(payload: noncanonicalPayload, userName: 'Alice'), throwsArgumentError);
      expect(participant.userService.currentIdentity, isNull);
      expect(participant.fs.files.keys, everyElement(endsWith('device.json')));
    });

    test('joinFromInvitation rejects a reordered or whitespace-padded envelope before writing state', () async {
      final (owner, _) = await buildOnboardedHarness();
      final invitation = await owner.onboarding.createInvitation(participantName: 'Alice');
      final map = (jsonDecode(utf8.decode(base64UrlDecode(invitation.payload))) as Map<String, dynamic>);
      final reordered = <String, dynamic>{for (final key in map.keys.toList().reversed) key: map[key]};
      final payload = base64UrlEncodeNoPad(utf8.encode('  ${jsonEncode(reordered)}\n'));

      final participant = await buildUserDeviceHarness();
      await expectLater(participant.onboarding.joinFromInvitation(payload: payload, userName: 'Alice'), throwsArgumentError);
      expect(participant.userService.currentIdentity, isNull);
      expect(participant.fs.files.keys, everyElement(endsWith('device.json')));
    });

    for (final field in ['pn', 'sec', 'ou', 'ok']) {
      test('tampering with $field fails invitation verification and writes no state', () async {
        final (owner, _) = await buildOnboardedHarness();
        final invitation = await owner.onboarding.createInvitation(participantName: 'Alice');
        final map = (jsonDecode(utf8.decode(base64UrlDecode(invitation.payload))) as Map<String, dynamic>);
        map[field] = field == 'ok' ? validPublicKey(99) : 'tampered';
        final tampered = base64UrlEncodeNoPad(canonicalJson.encode(map));

        final participant = await buildUserDeviceHarness();
        await expectLater(
          participant.onboarding.joinFromInvitation(payload: tampered, userName: 'Alice'),
          throwsA(isA<OnboardingError>().having((e) => e.reason, 'reason', OnboardingErrorReason.invitationVerificationFailed)),
        );
        expect(participant.userService.currentIdentity, isNull);
        expect(participant.fs.files.keys, everyElement(endsWith('device.json')));
      });
    }

    test('duplicate keys in an invitation payload are rejected as malformed', () async {
      final (owner, _) = await buildOnboardedHarness();
      final invitation = await owner.onboarding.createInvitation(participantName: 'Alice');
      final json = utf8.decode(base64UrlDecode(invitation.payload));
      final duplicate = json.replaceFirst('"v":"dev"', '"v":"dev","v":"dev"');

      final participant = await buildUserDeviceHarness();
      await expectLater(participant.onboarding.joinFromInvitation(payload: base64UrlEncodeNoPad(utf8.encode(duplicate)), userName: 'Alice'), throwsArgumentError);
    });

    test('numeric invitation markers are invalid without identity, trust, or registry writes', () async {
      final (owner, _) = await buildOnboardedHarness();
      final invitation = await owner.onboarding.createInvitation(participantName: 'Alice');

      for (final marker in <Object?>[1, 2, 3, '2', null]) {
        final map = (jsonDecode(utf8.decode(base64UrlDecode(invitation.payload))) as Map<String, dynamic>);
        map['v'] = marker;
        final foreign = base64UrlEncodeNoPad(canonicalJson.encode(map));
        final participant = await buildUserDeviceHarness();
        await expectLater(
          participant.onboarding.joinFromInvitation(payload: foreign, userName: 'Alice'),
          throwsArgumentError,
          reason: 'unsupported marker: $marker',
        );
        expect(participant.userService.currentIdentity, isNull);
        expect(participant.fs.files.keys, everyElement(endsWith('device.json')));
      }
    });

    test('numeric join markers are invalid without authorization or source modification', () async {
      final (owner, _) = await buildOnboardedHarness();
      final invitation = await owner.onboarding.createInvitation(participantName: 'Alice');
      final participant = await buildUserDeviceHarness();
      final join = await participant.onboarding.joinFromInvitation(payload: invitation.payload, userName: 'Alice');
      final usersPath = p.join(owner.vault.currentVault.value!.rootPath, '.sync', 'users.json');
      final beforeUsers = owner.fs.files[usersPath];

      for (final marker in <Object?>[1, 2, 3, '2', null]) {
        final map = (jsonDecode(utf8.decode(base64UrlDecode(join.requestPayload))) as Map<String, dynamic>);
        map['v'] = marker;
        final foreign = base64UrlEncodeNoPad(canonicalJson.encode(map));
        await expectLater(owner.onboarding.confirmInvitation(requestPayload: foreign), throwsArgumentError, reason: 'unsupported marker: $marker');
        expect(owner.fs.files[usersPath], beforeUsers);
        expect((await owner.onboarding.listInvitations()).single.status, InvitationStatus.pending);
      }
    });

    test('tampering with the join request fails possession proof and leaves the invitation pending', () async {
      final (owner, _) = await buildOnboardedHarness();
      final invitation = await owner.onboarding.createInvitation(participantName: 'Alice');
      final participant = await buildUserDeviceHarness();
      final join = await participant.onboarding.joinFromInvitation(payload: invitation.payload, userName: 'Alice');

      final request = (jsonDecode(utf8.decode(base64UrlDecode(join.requestPayload))) as Map<String, dynamic>);
      request['name'] = 'Mallory';
      final tampered = base64UrlEncodeNoPad(canonicalJson.encode(request));

      await expectLater(
        owner.onboarding.confirmInvitation(requestPayload: tampered),
        throwsA(isA<OnboardingError>().having((e) => e.reason, 'reason', OnboardingErrorReason.joinPossessionProofFailed)),
      );
      expect((await owner.onboarding.listInvitations()).single.status, InvitationStatus.pending);
    });
  });

  group('OnboardingServiceImpl — restoreFromSeed compensation —', () {
    test('a failed device-registry write rolls back the restored identity, secrets, and orphan registry', () async {
      final (owner, ownerResult) = await buildOnboardedHarness();
      final b = await buildFreshDeviceOf(owner, ownerResult.owner.userId);
      final deviceRegistryPath = p.join(b.vault.currentVault.value!.rootPath, '.sync', 'devices', '${ownerResult.owner.userId}.json');
      final beforeFiles = Map<String, String>.of(b.fs.files);
      b.fs.failWritesWhere = (path) => path.startsWith(deviceRegistryPath);

      await expectLater(b.onboarding.restoreFromSeed(mnemonic: ownerResult.mnemonic), throwsA(isA<StateError>()));

      final identityPath = p.join(b.vault.currentVault.value!.rootPath, '.noetec', 'identity.json');
      expect(b.userService.currentIdentity, isNull);
      expect(b.fs.files.containsKey(identityPath), isFalse);
      expect(b.fs.files[deviceRegistryPath], beforeFiles[deviceRegistryPath]);
      expect(b.fs.files.keys.where((k) => k.endsWith('.tmp')), isEmpty);
      expect(
        b.fs.files,
        containsPair(p.join(b.vault.currentVault.value!.rootPath, '.sync', 'users.json'), beforeFiles[p.join(b.vault.currentVault.value!.rootPath, '.sync', 'users.json')]),
      );
      expect(b.keyStore.debugStore, isEmpty);

      b.fs.failWritesWhere = null;
      final restored = await b.onboarding.restoreFromSeed(mnemonic: ownerResult.mnemonic);
      expect(restored.identity.publicKey, ownerResult.owner.publicKey);
      expect(b.fs.files.containsKey(deviceRegistryPath), isTrue);
    });

    test('a private-key read failure after restoreIdentity rolls back all created secrets', () async {
      final (owner, ownerResult) = await buildOnboardedHarness();
      final b = await buildFreshDeviceOf(owner, ownerResult.owner.userId);
      b.keyStore.privateReadFailure = StateError('injected key read failure');
      b.keyStore.failPrivateReadFromCall = 1;

      await expectLater(b.onboarding.restoreFromSeed(mnemonic: ownerResult.mnemonic), throwsA(isA<StateError>()));

      expect(b.userService.currentIdentity, isNull);
      expect(b.fs.files.containsKey(p.join(b.vault.currentVault.value!.rootPath, '.noetec', 'identity.json')), isFalse);
      expect(b.keyStore.debugStore, isEmpty);
    });

    test('a failed re-bind restores a pre-existing device registry byte-identical', () async {
      final (owner, ownerResult) = await buildOnboardedHarness();
      final b = await buildFreshDeviceOf(owner, ownerResult.owner.userId);
      final root = b.vault.currentVault.value!.rootPath;
      final deviceRegistryPath = p.join(root, '.sync', 'devices', '${ownerResult.owner.userId}.json');
      final preExisting = owner.fs.files[deviceRegistryPath]!;
      b.fs.files[deviceRegistryPath] = preExisting;
      b.fs.failWritesWhere = (path) => path.startsWith(deviceRegistryPath);

      await expectLater(b.onboarding.restoreFromSeed(mnemonic: ownerResult.mnemonic), throwsA(isA<StateError>()));

      expect(b.fs.files[deviceRegistryPath], preExisting);
      expect(b.fs.files.containsKey('$deviceRegistryPath.tmp'), isFalse);
    });

    test('a failure on a device that already holds the same identity does not delete the pre-existing identity', () async {
      final (owner, ownerResult) = await buildOnboardedHarness();
      final b = await buildFreshDeviceOf(owner, ownerResult.owner.userId);
      await b.onboarding.restoreFromSeed(mnemonic: ownerResult.mnemonic);
      final identityPath = p.join(b.vault.currentVault.value!.rootPath, '.noetec', 'identity.json');
      final beforeIdentity = b.fs.files[identityPath];
      final beforeSecrets = b.keyStore.debugStore;

      final deviceRegistryPath = p.join(b.vault.currentVault.value!.rootPath, '.sync', 'devices', '${ownerResult.owner.userId}.json');
      b.fs.failWritesWhere = (path) => path.startsWith(deviceRegistryPath);

      await expectLater(b.onboarding.restoreFromSeed(mnemonic: ownerResult.mnemonic), throwsA(isA<StateError>()));

      expect(b.userService.currentIdentity, isNotNull);
      expect(b.fs.files[identityPath], beforeIdentity);
      expect(b.keyStore.debugStore, beforeSecrets);
    });

    test('refuses to overwrite a different existing identity before writing anything', () async {
      final (owner, ownerResult) = await buildOnboardedHarness();
      final (otherOwner, otherResult) = await buildOnboardedHarness();
      final b = await buildFreshDeviceOf(owner, ownerResult.owner.userId);
      await b.userService.restoreIdentity(b.vault.currentVault.value!.rootPath, b.vault.currentVault.value!.id, otherResult.mnemonic);
      final beforeFiles = Map<String, String>.of(b.fs.files);
      final beforeSecrets = b.keyStore.debugStore;

      await expectLater(
        b.onboarding.restoreFromSeed(mnemonic: ownerResult.mnemonic),
        throwsA(isA<OnboardingError>().having((e) => e.reason, 'reason', OnboardingErrorReason.deviceAlreadyHasIdentity)),
      );

      expect(b.fs.files, beforeFiles);
      expect(b.keyStore.debugStore, beforeSecrets);
    });
  });
}
