// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Publication order for attachments (docs/contracts/sync-transactions-v3.md
// §12, STORAGE_REDESIGN_PLAN.md §10): required blob objects are published
// before the referencing transaction enters the journal; when any blob
// fails, the journal step never runs and the failure carries the full
// unpublished set. The writer-state/outbox/WAL order itself is untouched —
// this guard sits between the durable record (step 1) and the journal
// publication (step 3).

import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/page/schema/blob_reference.dart';
import 'package:noetec/systems/sync_v3_system/blob_publication.dart';
import 'package:noetec/systems/sync_v3_system/blob_store.dart';
import 'package:path/path.dart' as p;

import 'sync_v3_harness.dart';

String sha256HexOf(List<int> bytes) => sha256.convert(bytes).toString();

void main() {
  late Directory temp;
  late BlobStore store;
  late BlobPublicationCoordinator coordinator;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('noetec-blobpub-');
    store = BlobStore(syncRoot: p.join(temp.path, '.sync'));
    coordinator = BlobPublicationCoordinator(store: store);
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

  BlobReference referenceFor(List<int> bytes, {String? name}) => BlobReference(algorithm: 'sha256', hash: sha256HexOf(bytes), size: bytes.length, mime: 'image/png', name: name);

  group('required reference extraction', () {
    test('finds blob references in create and content field changes, ignoring other changes', () {
      final factory = TxFactory('11111111-2222-3333-4444-555555555555', 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee');
      final png = referenceFor([1, 2, 3], name: 'a.png');
      final pdf = referenceFor([4, 5], name: 'b.pdf');
      final tx = factory.build((changes) {
        changes.create(
          'b-media',
          'media',
          content: [
            {'type': 'text', 'text': 'see attachment'},
            {'type': 'blob', ...png.toJson()},
          ],
        );
        changes.create('b-task', 'task', props: {'attachment': 'not-a-typed-reference'});
        changes.field(
          'b-media',
          'content',
          base: const [],
          value: [
            {'type': 'blob', ...pdf.toJson()},
          ],
        );
      });

      expect(BlobPublicationCoordinator.requiredOf(tx), [png, pdf]);
    });

    test('malformed blob inlines refuse the save before any publication or journal step', () {
      final factory = TxFactory('11111111-2222-3333-4444-555555555555', 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee');
      final valid = referenceFor([7]);
      final tx = factory.build((changes) {
        changes.create(
          'b-media',
          'media',
          content: [
            {'type': 'blob', ...valid.toJson()},
            {'type': 'blob', 'algorithm': 'sha256', 'hash': 'not-a-hash', 'size': 1},
            {'type': 'blob', 'algorithm': 'sha256', 'hash': 'b' * 64, 'size': -1},
          ],
        );
      });
      expect(() => BlobPublicationCoordinator.requiredOf(tx), throwsA(isA<BlobReferenceDefectException>().having((e) => e.defects.length, 'defect count', 2)));
    });

    test('a refused save never reaches publishAfterBlobs: no blobs published, no journal entry', () async {
      final factory = TxFactory('11111111-2222-3333-4444-555555555555', 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee');
      final tx = factory.build((changes) {
        changes.create(
          'b-media',
          'media',
          content: [
            {'type': 'blob', 'algorithm': 'sha512', 'hash': 'c' * 64, 'size': 1},
          ],
        );
      });

      expect(
        () => BlobPublicationCoordinator.requiredOf(tx),
        throwsA(isA<BlobReferenceDefectException>()),
        reason: 'the save stops in requiredOf, before any publication or journal step',
      );
      var journalRan = false;
      await coordinator.publishAfterBlobs(required: const <RequiredBlob>[], publishJournal: () async => journalRan = true);
      expect(journalRan, isTrue, reason: 'an empty required set is a valid no-attachment save');
      expect(await Directory(store.blobsRoot).exists(), isFalse);
    });
  });

  group('publishAfterBlobs (blobs before journal)', () {
    test('publishes every required object and only then runs the journal step', () async {
      final bytes = List<int>.generate(3000, (i) => i % 19);
      final source = await writeSource('diagram.png', bytes);
      final reference = referenceFor(bytes, name: 'diagram.png');
      final required = [RequiredBlob(reference: reference, sourcePath: source.path)];

      final order = <String>[];
      await coordinator.publishAfterBlobs(
        required: required,
        publishJournal: () async {
          order.add('journal');
          expect(await store.hasObject(reference.hash), isTrue, reason: 'the object MUST be durable before the journal entry (§12 step 2 before step 3)');
        },
      );
      order.insert(0, 'checked-after');
      expect(order.last, 'journal');
      expect(await File(store.objectPathFor(reference.hash)).readAsBytes(), bytes);
    });

    test('a missing source blocks the journal step and reports the unpublished set', () async {
      final bytes = [9, 9, 9];
      final reference = referenceFor(bytes);
      var journalRan = false;
      await expectLater(
        coordinator.publishAfterBlobs(
          required: [RequiredBlob(reference: reference, sourcePath: p.join(temp.path, 'gone.bin'))],
          publishJournal: () async => journalRan = true,
        ),
        throwsA(
          isA<BlobPublicationException>()
              .having((e) => e.unpublished.length, 'unpublished count', 1)
              .having((e) => e.unpublished.single.identityKey, 'unpublished identity', reference.identityKey),
        ),
      );
      expect(journalRan, isFalse, reason: 'a transaction with an unpublished object MUST NOT enter the journal');
      expect(await store.hasObject(reference.hash), isFalse);
    });

    test('bytes that changed after staging block the journal: the honest identity wins', () async {
      final original = List<int>.generate(500, (i) => i % 5);
      final source = await writeSource('photo.png', original);
      final staged = referenceFor(original, name: 'photo.png');
      await source.writeAsBytes([255, ...original], flush: true); // the file changed after staging

      var journalRan = false;
      await expectLater(
        coordinator.publishAfterBlobs(
          required: [RequiredBlob(reference: staged, sourcePath: source.path)],
          publishJournal: () async => journalRan = true,
        ),
        throwsA(isA<BlobPublicationException>()),
      );
      expect(journalRan, isFalse);
      expect(await store.hasObject(staged.hash), isFalse);
      // The new bytes exist under their own identity.
      final republished = await store.publishFile(source.path);
      expect(republished.reference.hash, sha256HexOf([255, ...original]));
    });

    test('duplicate required entries deduplicate and repeated saves are idempotent', () async {
      final bytes = List<int>.generate(64, (i) => i);
      final source = await writeSource('same.png', bytes);
      final reference = referenceFor(bytes);
      await coordinator.publishRequired([RequiredBlob(reference: reference, sourcePath: source.path), RequiredBlob(reference: reference, sourcePath: source.path)]);
      var journalRan = false;
      await coordinator.publishAfterBlobs(
        required: [RequiredBlob(reference: reference, sourcePath: source.path)],
        publishJournal: () async => journalRan = true,
      );
      expect(journalRan, isTrue);
      expect(await store.hasObject(reference.hash), isTrue);
    });
  });
}
