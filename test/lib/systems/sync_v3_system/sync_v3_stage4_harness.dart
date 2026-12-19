// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Shared fixtures for the sync v3 stage-4 integration tests: real
// two-folder vault pairs with signed registries, real published segment
// files, and pipelines talking through FileSyncTransport — the scenarios
// exercise actual bytes on disk, not in-memory fakes.

import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:noetec/entity/hlc.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/service/canonical_json.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/systems/registry_system/registry_models.dart';
import 'package:noetec/systems/registry_system/registry_signing.dart';
import 'package:noetec/systems/stream_v3_system/segment_file_publisher.dart';
import 'package:noetec/systems/stream_v3_system/segment_owner_writer.dart';
import 'package:noetec/systems/sync_v3_system/sync_authorization.dart';
import 'package:noetec/systems/sync_v3_system/sync_discovery.dart';
import 'package:path/path.dart' as p;

final crypto = CryptoServiceImpl();

/// Shared registry signer over the real crypto service.
final RegistrySigning registrySigning = RegistrySigning(crypto);

const userA = '11111111-2222-3333-4444-555555555555';
const userB = '22222222-2222-3333-4444-555555555556';
const dev1 = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee';
const dev2 = 'bbbbbbbb-bbbb-cccc-dddd-eeeeeeeeeeee';
const devX = 'cccccccc-bbbb-cccc-dddd-eeeeeeeeeeee';

final streamA1 = StreamId(userA, dev1);
final streamA2 = StreamId(userA, dev2);
final streamBX = StreamId(userB, devX);

Hlc hlc(int ms, {int counter = 1, String node = 'a1b2c3d4'}) => Hlc(physicalMs: ms, counter: counter, deviceId: node);

/// One vault on disk: `.sync` with registries plus an optional published
/// stream.
final class TestVault {
  TestVault._(this.root, this.ownerKeys);

  final Directory root;
  final ({String publicKeyBase64Url, String privateKeyBase64Url}) ownerKeys;

  String get syncRoot => p.join(root.path, '.sync');

  String streamDir(StreamId stream) => p.join(syncRoot, syncStreamsDirName, stream.canonical);

  Future<void> writeFile(String nativePath, List<int> bytes) async {
    final file = File(nativePath);
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes);
  }

  Future<void> publishActive(StreamId stream, List<SyncTransaction> transactions, {String segmentId = 'seg-0001'}) =>
      _publish(stream, transactions, segmentId: segmentId, sealed: false);

  Future<void> publishSealed(StreamId stream, List<SyncTransaction> transactions, {String segmentId = 'seg-0001'}) =>
      _publish(stream, transactions, segmentId: segmentId, sealed: true);

  Future<void> _publish(StreamId stream, List<SyncTransaction> transactions, {required String segmentId, required bool sealed, String? privateKeyBase64Url}) async {
    await Directory(streamDir(stream)).create(recursive: true);
    final writer = SegmentOwnerWriter(streamId: stream, segmentId: segmentId, privateKeyBase64Url: privateKeyBase64Url ?? ownerKeys.privateKeyBase64Url, crypto: crypto);
    var bytes = <int>[];
    for (final tx in transactions) {
      bytes = await writer.append(tx);
    }
    if (sealed) bytes = await writer.finalize();
    final fileName = sealed ? sealedSegmentFileName(segmentId) : activeSegmentFileName(segmentId);
    await IoSegmentPublisher().publishAtomic(p.join(streamDir(stream), fileName), bytes);
  }
}

/// Builds the signed registry files (owner [userA] with devices [dev1] and
/// [dev2]; optionally [extraUsers]/[extraDevices] for negative tests) and
/// returns the canonical bytes plus the owner key pair.
Future<({List<int> usersJson, Map<String, List<int>> deviceJsons, ({String publicKeyBase64Url, String privateKeyBase64Url}) ownerKeys})> buildRegistries({
  List<UserRecord> extraUsers = const [],
  List<DeviceRecord> devices = const [],
  bool includeDefaultDevices = true,
  int revisionMs = 1700000000100,
}) async {
  final ownerPair = await crypto.deriveIdentityKeyPair(Uint8List(32));
  final ownerKeys = (publicKeyBase64Url: ownerPair.publicKeyBase64Url, privateKeyBase64Url: ownerPair.privateKeyBase64Url);
  final allDevices = <DeviceRecord>[
    if (includeDefaultDevices) DeviceRecord(deviceId: dev1, name: 'Device 1', addedAt: hlc(1700000000000), updatedAt: hlc(1700000000000), removedAt: null, signature: ''),
    if (includeDefaultDevices) DeviceRecord(deviceId: dev2, name: 'Device 2', addedAt: hlc(1700000000001), updatedAt: hlc(1700000000001), removedAt: null, signature: ''),
    ...devices,
  ];
  final users = UserRegistry(
    version: 2,
    revision: hlc(revisionMs),
    parent: null,
    ownerUserId: userA,
    users: [
      UserRecord(
        userId: userA,
        name: 'Owner',
        publicKey: ownerKeys.publicKeyBase64Url,
        historicalKeys: const [],
        permissions: const ['write'],
        updatedAt: hlc(revisionMs),
        removedAt: null,
        signature: '',
      ),
      ...extraUsers,
    ],
    signature: '',
  );
  final signedUsers = await registrySigning.signUserRegistry(users, ownerPrivateKey: ownerKeys.privateKeyBase64Url);
  final deviceRegistry = DeviceRegistry(version: 2, revision: hlc(revisionMs), parent: null, userId: userA, devices: allDevices, signature: '');
  final signedDevices = await registrySigning.signDeviceRegistry(deviceRegistry, userPrivateKey: ownerKeys.privateKeyBase64Url);
  return (usersJson: canonicalJson.encode(signedUsers.toWireMap()), deviceJsons: {userA: canonicalJson.encode(signedDevices.toWireMap())}, ownerKeys: ownerKeys);
}

/// Writes (or replaces) the signed registry files inside an existing vault —
/// simulating a registry refresh arriving through the shared folder.
Future<void> installRegistries(TestVault vault, List<int> usersJson, Map<String, List<int>> deviceJsons) async {
  await vault.writeFile(p.join(vault.syncRoot, 'users.json'), usersJson);
  for (final entry in deviceJsons.entries) {
    await vault.writeFile(p.join(vault.syncRoot, 'devices', '${entry.key}.json'), entry.value);
  }
}

/// Creates a vault directory with the given registry bytes on disk.
Future<TestVault> createVault(
  Directory parent,
  String name,
  List<int> usersJson,
  Map<String, List<int>> deviceJsons,
  ({String publicKeyBase64Url, String privateKeyBase64Url}) ownerKeys,
) async {
  final root = Directory(p.join(parent.path, name));
  await root.create(recursive: true);
  final vault = TestVault._(root, ownerKeys);
  await installRegistries(vault, usersJson, deviceJsons);
  return vault;
}

/// Loads the vault's registry files through the real verification path.
Future<VerifiedRegistries> loadRegistries(TestVault vault) async {
  final usersFile = File(p.join(vault.syncRoot, 'users.json'));
  final devicesDir = Directory(p.join(vault.syncRoot, 'devices'));
  final deviceJsons = <String, List<int>>{};
  if (await devicesDir.exists()) {
    await for (final entity in devicesDir.list()) {
      if (entity is File) {
        final fileName = p.basename(entity.path);
        if (fileName.endsWith('.json')) {
          deviceJsons[fileName.substring(0, fileName.length - '.json'.length)] = await entity.readAsBytes();
        }
      }
    }
  }
  final result = await SyncRegistriesLoader(
    crypto: crypto,
  ).verify(ownerUserId: userA, trustedOwnerKey: vault.ownerKeys.publicKeyBase64Url, usersJson: await usersFile.readAsBytes(), deviceJsons: deviceJsons);
  if (!result.accepted || result.registries == null) {
    throw StateError('test registries failed verification: ${result.failures.map((failure) => failure.toString()).join('; ')}');
  }
  return result.registries!;
}

/// Builds [count] transactions on [stream]: seq 1 creates [blockId] as a
/// page root, later transactions edit its content. HLC keys stay near the
/// test clock unless [futureMs] shifts them.
List<SyncTransaction> buildTransactions(StreamId stream, String blockId, int count, {int startMs = 1700000001000, int? futureMs}) {
  final txs = <SyncTransaction>[];
  SyncTransaction? prev;
  for (var seq = 1; seq <= count; seq++) {
    final txId = TransactionId(stream, seq);
    final changes = <TxChange>[];
    if (seq == 1) {
      changes.add(
        CreateBlockChange(
          blockId: blockId,
          type: 'page',
          parentId: null,
          orderKey: 'n',
          content: [
            {'type': 'text', 'text': '$blockId v$seq'},
          ],
        ),
      );
    } else {
      changes.add(
        FieldValueChange(
          blockId: blockId,
          field: 'content',
          base: [ValueVersionId(TransactionId(stream, seq - 1), 0)],
          version: ValueVersionId(txId, 0),
          value: [
            {'type': 'text', 'text': '$blockId v$seq'},
          ],
          policy: 'conflict',
        ),
      );
    }
    final ms = (futureMs != null && seq == count) ? futureMs : startMs + seq * 10;
    final tx = SyncTransaction(
      streamId: stream,
      seq: seq,
      hlcKey: hlc(ms, counter: seq).toKey(),
      parents: prev == null ? const [] : [prev.txId],
      changes: changes,
    );
    txs.add(tx);
    prev = tx;
  }
  return txs;
}

String sha256Hex(List<int> bytes) => sha256.convert(bytes).toString();

/// Foreign vault facade that signs with a key the registries do not know.
final class TestVaultForForeign {
  TestVaultForForeign(this.host, this.keys);

  final TestVault host;
  final ({String publicKeyBase64Url, String privateKeyBase64Url}) keys;

  Future<void> publishActive(StreamId stream, List<SyncTransaction> transactions) =>
      host._publish(stream, transactions, segmentId: 'seg-0001', sealed: false, privateKeyBase64Url: keys.privateKeyBase64Url);
}
