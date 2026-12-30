// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:logging/logging.dart';
import 'package:noetec/service/file_system_service.dart';
import 'package:noetec/service/trust_store.dart';
import 'package:path/path.dart' as p;

import '../../helpers/test_fakes.dart';

void main() {
  late FakeFileSystemService fs;
  late TrustStoreImpl store;
  final records = <LogRecord>[];
  late StreamSubscription<void> logSubscription;

  final vaultRoot = p.join('vault');
  final storePath = p.join(vaultRoot, '.noetec', 'trusted_keys.json');
  const deviceA = 'device-a';
  const deviceB = 'device-b';
  const userA = 'user-a';
  const keyA = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
  const keyAAlt = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
  const keyB = 'ccccccccccccccccccccccccccccccccccccccccc';

  // Route every log record (including the store's private
  // `Logger('trust_store')` records, which propagate to the root) into
  // [records] for the substitution-reporting assertions (openspec/reference/sync-security-v3.md §9:
  // verification failures MUST be reported with the affected source and
  // reason).
  setUpAll(() {
    logSubscription = Logger.root.onRecord.listen(records.add);
  });

  tearDownAll(() => logSubscription.cancel());

  setUp(() {
    fs = FakeFileSystemService();
    records.clear();
    store = TrustStoreImpl(fs);
  });

  group('TrustStoreImpl — first observation from sync (no TOFU) —', () {
    test('an unseen sync key is not pinned, not trusted, and not persisted', () async {
      final decision = await store.observeKey(vaultRoot, deviceA, keyA);

      // Contract: openspec/reference/sync-security-v3.md §2 (shared-folder contents MUST NOT
      // automatically establish or replace the trusted key; trust is
      // established locally at vault creation or through a trusted invitation
      // — never by first observation) and §3.2 (an invitation alone does not
      // authorize sync participation).
      expect(decision, isA<TrustUntrusted>());
      expect(await store.pinnedKeys(vaultRoot), isEmpty, reason: 'a sync observation must not establish trusted state');
      expect(fs.files.containsKey(storePath), isFalse, reason: 'a sync observation must not write the trust store');
    });

    test('a first observation of the owner key from sync does not establish the trusted owner key', () async {
      // Contract: openspec/reference/sync-security-v3.md §2 ("The owner key is established
      // locally when a vault is created and through a trusted invitation when
      // a user joins. Shared-folder contents MUST NOT automatically establish
      // or replace it.") — first observation of an owner key from sync is not
      // a trusted procedure.
      await store.observeKey(vaultRoot, userA, keyA);

      expect(await store.pinnedKeys(vaultRoot), isEmpty);
      expect(fs.files.containsKey(storePath), isFalse);
    });
  });

  group('TrustStoreImpl — store mechanics —', () {
    test('pinned keys survive a store reload (read-modify-write, not clobber)', () async {
      await seedTrustedKeys(fs, vaultRoot, {deviceA: keyA, deviceB: keyB});

      final reloaded = TrustStoreImpl(fs);
      expect(await reloaded.pinnedKeys(vaultRoot), {deviceA: keyA, deviceB: keyB});
    });

    test('pinnedKeys returns an unmodifiable snapshot', () async {
      await seedTrustedKeys(fs, vaultRoot, {deviceA: keyA});

      final keys = await store.pinnedKeys(vaultRoot);
      expect(keys, {deviceA: keyA});
      expect(() => keys[deviceB] = keyB, throwsUnsupportedError);
    });
  });

  group('TrustStoreImpl — equal key (verify) —', () {
    test('observing the same key again verifies without rewriting the store', () async {
      await seedTrustedKeys(fs, vaultRoot, {deviceA: keyA});
      final firstWrite = fs.files[storePath];

      final decision = await store.observeKey(vaultRoot, deviceA, keyA);

      expect(decision, isA<TrustVerified>());
      expect((decision as TrustVerified).key, keyA);
      expect(fs.files[storePath], firstWrite, reason: 'a matching observation must not rewrite the store');
    });

    test('device and user ids share one key namespace per file', () async {
      await seedTrustedKeys(fs, vaultRoot, {deviceA: keyA, userA: keyAAlt});

      expect(await store.observeKey(vaultRoot, deviceA, keyA), isA<TrustVerified>());
      expect(await store.observeKey(vaultRoot, userA, keyAAlt), isA<TrustVerified>());
      // One map keyed by identifier: userA's entry does not interfere with
      // deviceA's stored key.
      final decision = await store.observeKey(vaultRoot, deviceA, keyAAlt);
      expect(decision, isA<TrustSubstituted>());
      expect((decision as TrustSubstituted).storedKey, keyA);
    });
  });

  group('TrustStoreImpl — key substitution (sync-security-v3 §2 — a locally trusted key is not replaced by sync) —', () {
    test('a different key is rejected, both keys are logged, and the stored key stays authoritative', () async {
      await seedTrustedKeys(fs, vaultRoot, {deviceA: keyA});

      final decision = await store.observeKey(vaultRoot, deviceA, keyAAlt);

      expect(decision, isA<TrustSubstituted>());
      final substituted = decision as TrustSubstituted;
      expect(substituted.storedKey, keyA);
      expect(substituted.observedKey, keyAAlt);

      // The store must still hold the original key — the substitution is not
      // applied until the user confirms.
      expect(jsonDecode(fs.files[storePath]!), {deviceA: keyA});

      // Both keys are reported to the user via package:logging (openspec/reference/sync-security-v3.md §9).
      final mismatchRecords = records.where((r) => r.level == Level.WARNING && r.message.contains(keyA) && r.message.contains(keyAAlt)).toList();
      expect(mismatchRecords, isNotEmpty, reason: 'key substitution must be logged with both keys');
    });

    test('repeat substitution observations stay rejected while the stored key is unchanged', () async {
      await seedTrustedKeys(fs, vaultRoot, {deviceA: keyA});
      await store.observeKey(vaultRoot, deviceA, keyAAlt);

      expect(await store.observeKey(vaultRoot, deviceA, keyAAlt), isA<TrustSubstituted>());
      expect(jsonDecode(fs.files[storePath]!), {deviceA: keyA});
    });

    test('observing the original key after a substitution verifies normally', () async {
      await seedTrustedKeys(fs, vaultRoot, {deviceA: keyA});
      await store.observeKey(vaultRoot, deviceA, keyAAlt);

      expect(await store.observeKey(vaultRoot, deviceA, keyA), isA<TrustVerified>());
    });

    test('confirmKey adopts the new key, persists it, and subsequent observation verifies', () async {
      await seedTrustedKeys(fs, vaultRoot, {deviceA: keyA});
      await store.observeKey(vaultRoot, deviceA, keyAAlt);

      await store.confirmKey(vaultRoot, deviceA, keyAAlt);

      expect(jsonDecode(fs.files[storePath]!), {deviceA: keyAAlt});
      expect(await store.observeKey(vaultRoot, deviceA, keyAAlt), isA<TrustVerified>());
    });

    test('confirmKey throws for an identifier that was never pinned', () async {
      expect(() => store.confirmKey(vaultRoot, deviceA, keyA), throwsArgumentError);
      // A failed confirmation leaves the store untouched.
      expect(fs.files.containsKey(storePath), isFalse);
    });
  });

  group('TrustStoreImpl — file location and format —', () {
    test('a production store write lands under .noetec/, never under .sync/', () async {
      // Production write path: locally trusted key, observed substitution,
      // user-confirmed adoption (confirmKey persists the store).
      await seedTrustedKeys(fs, vaultRoot, {deviceA: keyA});
      await store.observeKey(vaultRoot, deviceA, keyAAlt);
      await store.confirmKey(vaultRoot, deviceA, keyAAlt);

      expect(fs.files.keys, contains(storePath));
      expect(fs.files.keys.where((path) => p.split(path).contains('.sync')), isEmpty);
    });

    test('the store is per-vault: a second vault starts empty', () async {
      await seedTrustedKeys(fs, vaultRoot, {deviceA: keyA});

      expect(await store.pinnedKeys('/other-vault'), isEmpty);
    });

    test('a malformed store file throws FormatException instead of silently re-arming trust', () async {
      fs.files[storePath] = 'not json at all';

      expect(store.observeKey(vaultRoot, deviceA, keyA), throwsFormatException);
    });

    test('a non-object store file throws FormatException', () async {
      fs.files[storePath] = jsonEncode(['a-list']);

      expect(store.pinnedKeys(vaultRoot), throwsFormatException);
    });

    test('a store entry that is not a string value throws FormatException', () async {
      fs.files[storePath] = jsonEncode({'device-a': 42});

      expect(store.pinnedKeys(vaultRoot), throwsFormatException);
    });
  });

  group('TrustStoreImpl — reset (local trusted state) —', () {
    test('reset removes the store', () async {
      await seedTrustedKeys(fs, vaultRoot, {deviceA: keyA});

      await store.reset(vaultRoot);

      expect(fs.files.containsKey(storePath), isFalse);
    });

    test('after reset a sync observation still does not establish trust (no TOFU re-arm)', () async {
      await seedTrustedKeys(fs, vaultRoot, {deviceA: keyA});
      await store.reset(vaultRoot);

      // Contract: openspec/reference/sync-security-v3.md §2 (shared-folder contents MUST NOT
      // automatically establish or replace the trusted key — reset does not
      // re-arm first-observation trust).
      expect(await store.observeKey(vaultRoot, deviceA, keyA), isA<TrustUntrusted>());
      expect(await store.pinnedKeys(vaultRoot), isEmpty);
      expect(fs.files.containsKey(storePath), isFalse);
    });

    test('reset is a no-op for a vault without a store file', () async {
      await store.reset(vaultRoot);
      expect(fs.files, isEmpty);
    });
  });

  group('TrustStoreImpl — establishKey (trusted invitation binding, sync-security-v3 §2/§3.2 step 2) —', () {
    test('pins a key that was not pinned and persists it outside .sync', () async {
      await store.establishKey(vaultRoot, userA, keyA);

      expect(await store.pinnedKeys(vaultRoot), {userA: keyA});
      expect(fs.files.containsKey(storePath), isTrue);
      expect(p.dirname(storePath), p.join(vaultRoot, '.noetec'), reason: 'trusted state is local, never synced');

      // The pinned key now verifies normally.
      expect(await store.observeKey(vaultRoot, userA, keyA), isA<TrustVerified>());
    });

    test('is idempotent for the same key', () async {
      await store.establishKey(vaultRoot, userA, keyA);
      await store.establishKey(vaultRoot, userA, keyA);

      expect(await store.pinnedKeys(vaultRoot), {userA: keyA});
    });

    test('refuses to replace a pinned key (substitution requires an explicit confirm)', () async {
      await store.establishKey(vaultRoot, userA, keyA);

      // openspec/reference/sync-security-v3.md §2: the stored key stays authoritative.
      await expectLater(store.establishKey(vaultRoot, userA, keyAAlt), throwsStateError);
      expect(await store.pinnedKeys(vaultRoot), {userA: keyA});

      // An explicit user confirmation adopts the new key.
      await store.confirmKey(vaultRoot, userA, keyAAlt);
      expect(await store.pinnedKeys(vaultRoot), {userA: keyAAlt});
    });

    test('different identifiers pin independently', () async {
      await store.establishKey(vaultRoot, userA, keyA);
      await store.establishKey(vaultRoot, deviceA, keyB);

      expect(await store.pinnedKeys(vaultRoot), {userA: keyA, deviceA: keyB});
    });
  });

  group('TrustStoreImpl — concurrent observations (per-vault lock) —', () {
    test('concurrent first observations on one vault do not establish trust and do not race', () async {
      final concurrentFs = _YieldingFileSystemService();
      final concurrentStore = TrustStoreImpl(concurrentFs);

      final decisions = await Future.wait([
        concurrentStore.observeKey(vaultRoot, deviceA, keyA),
        concurrentStore.observeKey(vaultRoot, deviceB, keyB),
        concurrentStore.observeKey(vaultRoot, userA, keyAAlt),
      ]);

      expect(decisions, everyElement(isA<TrustUntrusted>()));
      expect(await concurrentStore.pinnedKeys(vaultRoot), isEmpty);
      expect(concurrentFs.files, isEmpty);
    });
  });

  group('TrustStoreImpl — atomic writes —', () {
    test('writes through a sibling .tmp file and renames it into place', () async {
      await store.establishKey(vaultRoot, deviceA, keyA);

      expect(fs.files[storePath], jsonEncode({deviceA: keyA}));
      expect(fs.files.containsKey('$storePath.tmp'), isFalse);
    });

    test('a failed temp write preserves the known-good store byte-for-byte', () async {
      final atomicFs = _YieldingFileSystemService();
      final atomicStore = TrustStoreImpl(atomicFs);
      await atomicStore.establishKey(vaultRoot, deviceA, keyA);
      final knownGood = atomicFs.files[storePath];

      atomicFs.failWritesWhere = (path) => path == '$storePath.tmp';
      await expectLater(atomicStore.establishKey(vaultRoot, deviceB, keyB), throwsA(isA<StateError>()));

      expect(atomicFs.files[storePath], knownGood);
      expect(atomicFs.files.containsKey('$storePath.tmp'), isFalse);
      expect(await atomicStore.pinnedKeys(vaultRoot), {deviceA: keyA});
    });

    test('a failed rename preserves the known-good store and releases the lock for retry', () async {
      final atomicFs = _YieldingFileSystemService();
      final atomicStore = TrustStoreImpl(atomicFs);
      await atomicStore.establishKey(vaultRoot, deviceA, keyA);
      final knownGood = atomicFs.files[storePath];

      atomicFs.failRenames = true;
      await expectLater(atomicStore.establishKey(vaultRoot, deviceB, keyB), throwsA(isA<StateError>()));

      expect(atomicFs.files[storePath], knownGood);
      expect(atomicFs.files.containsKey('$storePath.tmp'), isFalse);
      expect(await atomicStore.pinnedKeys(vaultRoot), {deviceA: keyA});

      atomicFs.failRenames = false;
      await atomicStore.establishKey(vaultRoot, deviceB, keyB);
      expect(await atomicStore.pinnedKeys(vaultRoot), {deviceA: keyA, deviceB: keyB});
    });

    test('concurrent key establishments on a yielding filesystem do not lose keys or expose partial JSON', () async {
      final concurrentFs = _YieldingFileSystemService();
      final concurrentStore = TrustStoreImpl(concurrentFs);
      await concurrentStore.establishKey(vaultRoot, deviceA, keyA);

      concurrentFs.renameGate = Completer<void>();
      final pending = concurrentStore.establishKey(vaultRoot, deviceB, keyB);
      await concurrentFs.renameStarted.future;

      expect(jsonDecode(concurrentFs.files[storePath]!), {deviceA: keyA});
      concurrentFs.renameGate!.complete();
      await pending;

      await Future.wait([concurrentStore.establishKey(vaultRoot, userA, keyAAlt), concurrentStore.confirmKey(vaultRoot, deviceA, keyAAlt)]);

      final persisted = jsonDecode(concurrentFs.files[storePath]!) as Map<String, dynamic>;
      expect(persisted, {deviceA: keyAAlt, deviceB: keyB, userA: keyAAlt});
      expect(concurrentFs.files.containsKey('$storePath.tmp'), isFalse);
    });
  });
}

/// Seeds `.noetec/trusted_keys.json` with already-locally-trusted [entries],
/// written directly in the store's existing on-disk format. Models a key
/// established through a local trusted procedure (vault creation or a trusted
/// invitation — openspec/reference/sync-security-v3.md §2), WITHOUT a TOFU first observation.
/// Test-only fixture; not a production API.
Future<void> seedTrustedKeys(FakeFileSystemService fs, String vaultRootPath, Map<String, String> entries) async {
  fs.files[p.join(vaultRootPath, '.noetec', 'trusted_keys.json')] = jsonEncode(entries);
}

/// An in-memory [IFileSystemService] that yields a macro-task inside
/// [readFile] and [writeFile], widening the read-modify-write window so that
/// concurrent calls interleave deterministically. Used to prove that the
/// trust store's per-vault lock actually provides mutual exclusion.
class _YieldingFileSystemService implements IFileSystemService {
  final Map<String, String> files = {};
  final Set<String> dirs = {};

  bool Function(String path)? failWritesWhere;
  bool failRenames = false;
  Completer<void>? renameGate;
  Completer<void> renameStarted = Completer<void>();

  Future<void> _yield() => Future<void>.delayed(Duration.zero);

  @override
  Future<bool> fileExists(String path) async => files.containsKey(path);

  @override
  Future<String> readFile(String path) async {
    await _yield();
    final content = files[path];
    if (content == null) throw StateError('missing file $path');
    return content;
  }

  @override
  Future<void> writeFile(String path, String content) async {
    await _yield();
    if (failWritesWhere?.call(path) ?? false) {
      throw StateError('injected write failure for $path');
    }
    files[path] = content;
  }

  @override
  Future<void> deleteFile(String path) async => files.remove(path);

  @override
  Future<void> deleteDirectory(String path) async {
    dirs.remove(path);
    dirs.removeWhere((dir) => dir.startsWith('$path/') || dir.startsWith(r'$path\'));
    files.removeWhere((key, _) => key.startsWith('$path/') || key.startsWith(r'$path\'));
  }

  @override
  Future<bool> directoryExists(String path) async => dirs.contains(path);

  @override
  Future<void> createDirectory(String path) async => dirs.add(path);

  @override
  Future<String?> pickDirectory() async => null;

  @override
  Future<List<FileEntry>> listDirectory(String path) async => [];

  @override
  Future<void> renameFileOrDirectory(String oldPath, String newPath) async {
    await _yield();
    if (!renameStarted.isCompleted) renameStarted.complete();
    await renameGate?.future;
    if (failRenames) throw StateError('injected rename failure for $oldPath');
    final content = files.remove(oldPath);
    if (content == null) throw StateError('missing rename source $oldPath');
    files[newPath] = content;
  }
}
