// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/json_values.dart';
import 'package:noetec/systems/storage_engine/vault_reader.dart';
import 'package:path/path.dart' as p;

import '../../../helpers/journal_test_vault.dart';

void main() {
  late Directory temp;

  setUp(() async => temp = await Directory.systemTemp.createTemp('noetec-vault-reader-'));
  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  Future<Map<String, String>> fileHashes(Directory root) async {
    final result = <String, String>{};
    await for (final entity in root.list(recursive: true)) {
      if (entity is File) result[p.relative(entity.path, from: root.path)] = sha256.convert(await entity.readAsBytes()).toString();
    }
    return result;
  }

  test('read-only replay returns pages without changing or creating local state', () async {
    final registries = await buildRegistries();
    final vault = await createVault(temp, 'vault', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
    await vault.publishActive(streamA1, buildTransactions(streamA1, 'page-1', 3));
    final before = await fileHashes(vault.root);
    final reader = await VaultReader.open(
      vaultRoot: vault.root.path,
      trust: VaultTrustAnchor(ownerUserId: userA, ownerPublicKey: registries.ownerKeys.publicKeyBase64Url),
    );

    final snapshot = await reader.verify();
    expect(snapshot.appliedTransactions, 3);
    expect(snapshot.isComplete, isTrue, reason: snapshot.issues.join('\n'));
    expect((await reader.listPages()).single.pageId, 'page-1');
    expect(await reader.readPage('page-1'), isNotNull);
    expect(await reader.readPage('missing'), isNull);
    reader.close();

    expect(await fileHashes(vault.root), before);
    expect(await Directory(p.join(vault.root.path, '.noetec')).exists(), isFalse);
    expect(() => reader.listPages(), throwsStateError);
  });

  test('identical journals materialize identical canonical states', () async {
    final registries = await buildRegistries();
    final a = await createVault(temp, 'a', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
    final b = await createVault(temp, 'b', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
    final transactions = buildTransactions(streamA1, 'page-1', 4);
    await a.publishActive(streamA1, transactions);
    await b.publishActive(streamA1, transactions);

    Future<VaultReadSnapshot> read(TestJournalVault vault) async {
      final reader = await VaultReader.open(
        vaultRoot: vault.root.path,
        trust: VaultTrustAnchor(ownerUserId: userA, ownerPublicKey: registries.ownerKeys.publicKeyBase64Url),
      );
      final snapshot = await reader.readSnapshot();
      reader.close();
      return snapshot;
    }

    final left = await read(a);
    final right = await read(b);
    expect(jsonDeepEquals(left.state.canonicalSnapshot(), right.state.canonicalSnapshot()), isTrue);
    expect(left.appliedTransactions, right.appliedTransactions);
  });

  test('a tampered segment is reported and its source is not repaired', () async {
    final registries = await buildRegistries();
    final vault = await createVault(temp, 'vault', registries.usersJson, registries.deviceJsons, registries.ownerKeys);
    await vault.publishActive(streamA1, buildTransactions(streamA1, 'page-1', 2));
    final file = File(p.join(vault.streamDir(streamA1), 'seg-0001.active.jsonl'));
    final tampered = (await file.readAsString()).replaceFirst('page-1 v1', 'page-1 vX');
    await file.writeAsString(tampered, flush: true);
    final before = await file.readAsBytes();
    final reader = await VaultReader.open(
      vaultRoot: vault.root.path,
      trust: VaultTrustAnchor(ownerUserId: userA, ownerPublicKey: registries.ownerKeys.publicKeyBase64Url),
    );

    final snapshot = await reader.readSnapshot();
    expect(snapshot.isComplete, isFalse);
    expect(snapshot.issues.join('\n'), contains('invalidSignature'));
    expect(snapshot.appliedTransactions, 0);
    expect(await file.readAsBytes(), before);
    reader.close();
  });
}
