// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Vault-wide CAS publication and verified delivery
// (docs/contracts/content-addressed-blobs-v1.md §2, §4 and the CAS matrix in
// STORAGE_REDESIGN_PLAN.md §14): identical bytes give one object, different
// bytes give different names, a repeated publication is idempotent, a
// partial or hash-mismatched object never becomes visible, and the source is
// never modified. Hashing is streaming: the large-file test would exhaust
// memory if the implementation buffered whole objects.

import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/page/schema/blob_reference.dart';
import 'package:noetec/systems/sync_v3_system/blob_store.dart';
import 'package:path/path.dart' as p;

String sha256HexOf(List<int> bytes) => sha256.convert(bytes).toString();

void main() {
  late Directory temp;
  late String syncRoot;
  late BlobStore store;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('noetec-blobs-');
    syncRoot = p.join(temp.path, '.sync');
    store = BlobStore(syncRoot: syncRoot);
  });

  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  Future<File> writeSource(String name, List<int> bytes) async {
    final file = File(p.join(temp.path, 'sources', name));
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes);
    return file;
  }

  Future<List<String>> leftoverTemps() async {
    final root = Directory(store.blobsRoot);
    if (!await root.exists()) return const [];
    return [
      for (final entity in root.listSync())
        if (p.basename(entity.path).startsWith('.incoming-')) p.basename(entity.path),
    ];
  }

  group('publication', () {
    test('identical bytes give one object; different bytes give different names', () async {
      final bytes = List<int>.generate(4096, (i) => i % 251);
      final a = await writeSource('a.bin', bytes);
      final b = await writeSource('b.bin', bytes);

      final first = await store.publishFile(a.path, mime: 'application/octet-stream', name: 'a.bin');
      expect(first.alreadyExisted, isFalse);
      expect(first.reference.hash, sha256HexOf(bytes));
      expect(first.reference.size, bytes.length);
      expect(first.path, p.join(store.blobsRoot, first.reference.hash.substring(0, 2), first.reference.hash));
      expect(File(first.path).existsSync(), isTrue);
      expect(await File(first.path).readAsBytes(), bytes, reason: 'the object is the exact original byte sequence');

      final second = await store.publishFile(b.path, mime: 'application/octet-stream', name: 'b.bin');
      expect(second.alreadyExisted, isTrue, reason: 'deduplication: same verified identity is success (§4)');
      expect(second.path, first.path);

      final different = await store.publishFile((await writeSource('c.bin', [1, ...bytes])).path);
      expect(different.reference.hash, isNot(first.reference.hash));
      expect(different.path, isNot(first.path));
      expect(await File(different.path).exists(), isTrue);

      // The sources were read, never moved or deleted.
      expect(await a.readAsBytes(), bytes);
      expect(await b.readAsBytes(), bytes);
      expect((await leftoverTemps()), isEmpty, reason: 'no temp survives a successful publication');
    });

    test('repeated publication of the same file is idempotent', () async {
      final file = await writeSource('same.bin', List<int>.generate(1000, (i) => i % 7));
      final first = await store.publishFile(file.path);
      final second = await store.publishFile(file.path);
      expect(second.alreadyExisted, isTrue);
      expect(second.path, first.path);
      expect(await store.hasObject(first.reference.hash), isTrue);
    });

    test('large file: streaming hash equals the one-shot digest and bytes survive', () async {
      final rnd = List<int>.generate(8 * 1024 * 1024, (i) => (i * 2654435761) % 256);
      final file = await writeSource('large.bin', rnd);
      final result = await store.publishFile(file.path);
      expect(result.reference.hash, sha256HexOf(rnd));
      expect(result.reference.size, rnd.length);
      expect(await File(result.path).readAsBytes(), rnd);
    });

    test('missing or non-file sources are rejected without touching the store', () async {
      expect(() => store.publishFile(p.join(temp.path, 'nope.bin')), throwsA(isA<BlobStoreException>()));
      expect(() => store.publishFile(temp.path), throwsA(isA<BlobStoreException>()), reason: 'a directory is not a blob source');
      expect(await Directory(store.blobsRoot).exists(), isFalse);
    });

    test('objectPathFor rejects traversal, uppercase, and short digests before any filesystem access', () {
      final valid = sha256HexOf([0]);
      expect(() => store.objectPathFor(valid.toUpperCase()), throwsArgumentError);
      expect(() => store.objectPathFor(valid.substring(0, 63)), throwsArgumentError);
      expect(() => store.objectPathFor('..${valid.substring(2)}'), throwsArgumentError);
      expect(() => store.objectPathFor('ab${'/'}${valid.substring(3)}'), throwsArgumentError);
      expect(store.objectPathFor(valid), p.join(store.blobsRoot, valid.substring(0, 2), valid));
    });
  });

  group('verified delivery (download-side temp/verify/publish)', () {
    BlobReference referenceFor(List<int> bytes) => BlobReference(algorithm: 'sha256', hash: sha256HexOf(bytes), size: bytes.length, mime: 'image/png', name: 'diagram.png');

    test('a verified stream is published atomically under its content-addressed name', () async {
      final bytes = List<int>.generate(100000, (i) => i % 13);
      final reference = referenceFor(bytes);
      final result = await store.receive(reference, Stream.fromIterable([bytes.sublist(0, 50000), bytes.sublist(50000)]));
      expect(result.alreadyExisted, isFalse);
      expect(result.reference, reference);
      expect(result.path, store.objectPathFor(reference.hash));
      expect(await File(result.path).readAsBytes(), bytes);
    });

    test('hash mismatch and short read are rejected: nothing is published and no temp survives', () async {
      final bytes = List<int>.generate(5000, (i) => i % 11);
      final reference = referenceFor(bytes);

      // Corrupt delivery: same size, different bytes.
      final corrupt = List<int>.of(bytes)..[123] = bytes[123] ^ 0xFF;
      expect(() => store.receive(reference, Stream.value(corrupt)), throwsA(isA<BlobVerificationException>()));
      expect(await store.hasObject(reference.hash), isFalse, reason: 'a hash-mismatched object MUST NOT become visible (§4)');

      // Short read: fewer bytes than the reference requires.
      expect(() => store.receive(reference, Stream.value(bytes.sublist(0, 4999))), throwsA(isA<BlobVerificationException>()));
      expect(await store.hasObject(reference.hash), isFalse);

      // Padded delivery: more bytes than the reference requires.
      expect(() => store.receive(reference, Stream.value([...bytes, 0])), throwsA(isA<BlobVerificationException>()));
      expect(await store.hasObject(reference.hash), isFalse);

      expect(await leftoverTemps(), isEmpty, reason: 'rejected deliveries clean their temp files');
    });

    test('repeated delivery is idempotent and never rewrites the object', () async {
      final bytes = List<int>.generate(2048, (i) => i % 3);
      final reference = referenceFor(bytes);
      final first = await store.receive(reference, Stream.value(bytes));
      final statBefore = await File(first.path).stat();
      final second = await store.receive(reference, Stream.value(bytes));
      final statAfter = await File(first.path).stat();
      expect(second.alreadyExisted, isTrue);
      expect(statAfter.modified, statBefore.modified, reason: 'the immutable object is not touched by a redelivery');
      expect(await File(first.path).readAsBytes(), bytes);
    });

    test('a failing read mid-stream rejects the delivery and leaves no partial object', () async {
      final bytes = List<int>.generate(10000, (i) => i % 17);
      final reference = referenceFor(bytes);
      Stream<List<int>> failing() async* {
        yield bytes.sublist(0, 100);
        throw const FileSystemException('simulated read failure');
      }

      expect(() => store.receive(reference, failing()), throwsA(isA<FileSystemException>()));
      expect(await store.hasObject(reference.hash), isFalse);
      expect(await leftoverTemps(), isEmpty);
    });
  });

  group('untrusted existing content (planted corruption)', () {
    BlobReference referenceFor(List<int> bytes) => BlobReference(algorithm: 'sha256', hash: sha256HexOf(bytes), size: bytes.length, mime: 'image/png', name: 'diagram.png');

    /// Simulates the untrusted shared folder: bytes under a valid
    /// content-addressed name that do NOT hash to it.
    Future<void> plantCorrupt(String hash, List<int> bytes) async {
      final file = File(store.objectPathFor(hash));
      await file.parent.create(recursive: true);
      await file.writeAsBytes(bytes);
    }

    test('hasObject/open answer false/null until the stored bytes re-verify; a valid delivery repairs via temp+rename', () async {
      final bytes = List<int>.generate(6000, (i) => i % 13);
      final reference = referenceFor(bytes);
      await plantCorrupt(reference.hash, List<int>.of(bytes)..[3] = bytes[3] ^ 0xFF);

      expect(await store.hasObject(reference.hash), isFalse, reason: 'a content-addressed path alone proves nothing');
      expect(await store.open(reference.hash), isNull, reason: 'corrupt copy is never served');

      final repaired = await store.receive(reference, Stream.value(bytes));
      expect(repaired.alreadyExisted, isFalse, reason: 'the corrupt copy was not the object');
      expect(await store.hasObject(reference.hash), isTrue);
      final stream = await store.open(reference.hash);
      final read = <int>[];
      await for (final chunk in stream!) {
        read.addAll(chunk);
      }
      expect(read, bytes, reason: 'the verified bytes replaced the corrupt copy atomically');
    });

    test('publishFile replaces a corrupt copy with the verified bytes', () async {
      final bytes = List<int>.generate(3000, (i) => i % 7);
      final reference = referenceFor(bytes);
      await plantCorrupt(reference.hash, List<int>.of(bytes)..[10] = bytes[10] ^ 0xFF);
      final source = await writeSource('good.bin', bytes);

      final result = await store.publishFile(source.path);
      expect(result.alreadyExisted, isFalse);
      expect(await File(result.path).readAsBytes(), bytes);
      expect(await store.hasObject(reference.hash), isTrue);
    });

    test('a wrong delivery leaves the corrupt copy untouched for the owner to republish', () async {
      final bytes = List<int>.generate(2000, (i) => i % 9);
      final reference = referenceFor(bytes);
      final planted = List<int>.of(bytes)..[5] = bytes[5] ^ 0xFF;
      await plantCorrupt(reference.hash, planted);

      final wrong = List<int>.generate(2000, (i) => (i * 7) % 256);
      await expectLater(store.receive(reference, Stream.value(wrong)), throwsA(isA<BlobVerificationException>()));
      expect(await File(store.objectPathFor(reference.hash)).readAsBytes(), planted, reason: 'we neither delete nor fake-repair what we cannot verify');
      expect(await store.hasObject(reference.hash), isFalse);
      expect(await leftoverTemps(), isEmpty);
    });

    test('idempotent redelivery of a verified object never subscribes to the incoming stream', () async {
      final bytes = List<int>.generate(4096, (i) => i % 5);
      final reference = referenceFor(bytes);
      await store.receive(reference, Stream.value(bytes));

      var listened = false;
      final result = await store.receive(reference, _ListenTrackingStream(() => listened = true));
      expect(result.alreadyExisted, isTrue);
      expect(listened, isFalse, reason: 'the transport keeps ownership of its stream; nothing is drained or cancelled here');
    });
  });

  group('open', () {
    test('returns the exact bytes when present and null when absent', () async {
      final bytes = [1, 2, 3, 4, 5];
      final file = await writeSource('small.bin', bytes);
      final published = await store.publishFile(file.path);
      final stream = await store.open(published.reference.hash);
      expect(stream, isNotNull);
      final read = <int>[];
      await for (final chunk in stream!) {
        read.addAll(chunk);
      }
      expect(read, bytes);
      expect(await store.open(sha256HexOf([255])), isNull);
    });
  });
}

/// A stream that records whether [listen] was ever called, without ever
/// emitting an event of its own.
final class _ListenTrackingStream extends Stream<List<int>> {
  _ListenTrackingStream(this._onListen);

  final void Function() _onListen;

  @override
  StreamSubscription<List<int>> listen(void Function(List<int> event)? onData, {Function? onError, void Function()? onDone, bool? cancelOnError}) {
    _onListen();
    return const Stream<List<int>>.empty().listen(onData, onError: onError, onDone: onDone, cancelOnError: cancelOnError);
  }
}
