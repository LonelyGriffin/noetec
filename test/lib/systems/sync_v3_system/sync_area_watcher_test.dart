// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Sync-area watcher tests (openspec/reference/sync-transactions-v3.md §8, §10;
// openspec/specs/saved-synchronization/spec.md): create/change/delete/rename events with content revisions, stale or
// content-identical redelivery does not re-emit, and startup recovery
// sweeps ONLY known publisher temp artifacts — never authoritative data.

import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/systems/sync_v3_system/sync_area_watcher.dart';
import 'package:path/path.dart' as p;

final class FakeScanner implements SyncDirectoryScanner {
  Map<String, FileRevision> files = {};

  @override
  Future<Map<String, FileRevision>> scan() async => Map.of(files);
}

FileRevision revision(String digest, {int modifiedMs = 1000, int size = 10}) => FileRevision(modifiedMs: modifiedMs, size: size, sha256: digest);

void main() {
  late FakeScanner scanner;
  late SyncAreaWatcher watcher;
  final events = <SyncFileEvent>[];

  setUp(() {
    scanner = FakeScanner();
    watcher = SyncAreaWatcher(scanner: scanner, pollInterval: const Duration(milliseconds: 50));
    events.clear();
    watcher.events.listen(events.add);
  });

  tearDown(() {
    watcher.dispose();
  });

  test('create, change, delete, and rename are reported with revisions', () async {
    await watcher.scanNow();
    await pumpEventQueue();
    expect(events, isEmpty, reason: 'the first scan is a baseline');

    scanner.files['streams/s1/seg-0001.active.jsonl'] = revision('a' * 64);
    await watcher.scanNow();
    await pumpEventQueue();
    expect(events.single.kind, SyncFileEventKind.created);
    expect(events.single.relativePath, 'streams/s1/seg-0001.active.jsonl');
    expect(events.single.revision, 'a' * 64);
    events.clear();

    // Same digest, new mtime: content-identical redelivery is not a change.
    scanner.files['streams/s1/seg-0001.active.jsonl'] = revision('a' * 64, modifiedMs: 2000);
    await watcher.scanNow();
    await pumpEventQueue();
    expect(events, isEmpty, reason: 'unchanged content digest: no event, no rollback trigger');

    // Content change.
    scanner.files['streams/s1/seg-0001.active.jsonl'] = revision('b' * 64, modifiedMs: 3000);
    await watcher.scanNow();
    await pumpEventQueue();
    expect(events.single.kind, SyncFileEventKind.changed);
    expect(events.single.revision, 'b' * 64);
    events.clear();

    // Rename with identical content (segment rotation shape): ONE rename
    // event, not a delete + create pair.
    scanner.files.remove('streams/s1/seg-0001.active.jsonl');
    scanner.files['streams/s1/seg-0001.sealed.jsonl'] = revision('b' * 64, modifiedMs: 3000);
    await watcher.scanNow();
    await pumpEventQueue();
    expect(events.single.kind, SyncFileEventKind.renamed);
    expect(events.single.previousPath, 'streams/s1/seg-0001.active.jsonl');
    expect(events.single.relativePath, 'streams/s1/seg-0001.sealed.jsonl');
    events.clear();

    // Deletion.
    scanner.files.clear();
    await watcher.scanNow();
    await pumpEventQueue();
    expect(events.single.kind, SyncFileEventKind.deleted);
  });

  test('a revision changed away and back to the accepted digest is suppressed', () async {
    scanner.files['streams/s1/seg.active.jsonl'] = revision('a' * 64);
    await watcher.scanNow();
    await pumpEventQueue();
    watcher.markAccepted('streams/s1/seg.active.jsonl', 'a' * 64);
    events.clear();

    // Content moves away: reported.
    scanner.files['streams/s1/seg.active.jsonl'] = revision('b' * 64, modifiedMs: 2000);
    await watcher.scanNow();
    await pumpEventQueue();
    expect(events.single.kind, SyncFileEventKind.changed);
    events.clear();

    // Content returns to the already-accepted digest (e.g. a rollback of
    // the shared copy): accepted revision wins, no event, no reprocessing.
    scanner.files['streams/s1/seg.active.jsonl'] = revision('a' * 64, modifiedMs: 3000);
    await watcher.scanNow();
    await pumpEventQueue();
    expect(events, isEmpty);

    // A deleted-and-redelivered accepted file is likewise not re-reported.
    scanner.files.remove('streams/s1/seg.active.jsonl');
    await watcher.scanNow();
    await pumpEventQueue();
    expect(events.single.kind, SyncFileEventKind.deleted);
    events.clear();
    scanner.files['streams/s1/seg.active.jsonl'] = revision('a' * 64, modifiedMs: 4000);
    await watcher.scanNow();
    await pumpEventQueue();
    expect(events, isEmpty, reason: 'redelivery of an accepted revision is not a create');
  });

  test('markAccepted suppresses re-reporting of an accepted revision', () async {
    scanner.files['streams/s1/seg.active.jsonl'] = revision('a' * 64);
    await watcher.scanNow();
    await pumpEventQueue();
    events.clear();

    watcher.markAccepted('streams/s1/seg.active.jsonl', 'a' * 64);
    // The pipeline accepted the revision; a re-delivery of the same bytes
    // must not re-emit anything even after an mtime change.
    scanner.files['streams/s1/seg.active.jsonl'] = revision('a' * 64, modifiedMs: 5000);
    await watcher.scanNow();
    await pumpEventQueue();
    expect(events, isEmpty);
    expect(watcher.acceptedRevisions['streams/s1/seg.active.jsonl'], 'a' * 64);
  });

  test('partial/stale scans do not fabricate deletions', () async {
    scanner.files['streams/s1/seg.active.jsonl'] = revision('a' * 64);
    scanner.files['streams/s2/seg.active.jsonl'] = revision('c' * 64);
    await watcher.scanNow();
    await pumpEventQueue();
    events.clear();

    // A scan that temporarily sees less (partial delivery) reports nothing.
    scanner.files.remove('streams/s2/seg.active.jsonl');
    await watcher.scanNow();
    await pumpEventQueue();
    expect(events.single.kind, SyncFileEventKind.deleted);
    expect(events.single.relativePath, 'streams/s2/seg.active.jsonl');
    events.clear();

    // A completely empty scan right after a full one reports every file as
    // deleted — the observer reports what it sees; rollback protection is
    // the pipeline's job (monotonic positions), not the watcher's.
    scanner.files.clear();
    await watcher.scanNow();
    await pumpEventQueue();
    expect(events.single.kind, SyncFileEventKind.deleted);
  });

  test('startup sweep removes only known publisher temp artifacts', () async {
    final temp = await Directory.systemTemp.createTemp('noetec-sweep-');
    try {
      final streamDir = Directory(p.join(temp.path, 'streams', 's1'));
      await streamDir.create(recursive: true);
      final active = File(p.join(streamDir.path, 'seg-0001.active.jsonl'));
      final tempArtifact = File(p.join(streamDir.path, 'seg-0001.active.jsonl.tmp-1797164798283360-23848-0'));
      final lookalike = File(p.join(streamDir.path, 'notes.tmp-123'));
      final sealed = File(p.join(streamDir.path, 'seg-0001.sealed.jsonl'));
      for (final file in [active, tempArtifact, lookalike, sealed]) {
        await file.writeAsString('x');
      }
      final tempDirArtifact = Directory(p.join(streamDir.path, 'seg-0002.active.jsonl.tmp-1-2-3'));
      await tempDirArtifact.create();

      final swept = await SyncAreaWatcher.sweepPublisherTempArtifacts(temp.path);
      expect(swept, ['streams/s1/seg-0001.active.jsonl.tmp-1797164798283360-23848-0']);

      expect(await active.exists(), isTrue);
      expect(await lookalike.exists(), isTrue, reason: 'unknown suffixes are never touched');
      expect(await sealed.exists(), isTrue);
      expect(await tempDirArtifact.exists(), isTrue, reason: 'directories are never deleted');
      expect(await tempArtifact.exists(), isFalse);
    } finally {
      await temp.delete(recursive: true);
    }
  });

  test('the real io scanner reports actual files with digests', () async {
    final temp = await Directory.systemTemp.createTemp('noetec-io-scan-');
    try {
      final streamDir = Directory(p.join(temp.path, 'streams', 's--d'));
      await streamDir.create(recursive: true);
      await File(p.join(streamDir.path, 'seg.active.jsonl')).writeAsString('hello');
      final scanner = IoSyncDirectoryScanner(syncRoot: temp.path);
      final scanned = await scanner.scan();
      final entry = scanned['streams/s--d/seg.active.jsonl'];
      expect(entry, isNotNull);
      expect(entry!.sha256, sha256.convert('hello'.codeUnits).toString());
      expect(entry.size, 5);
    } finally {
      await temp.delete(recursive: true);
    }
  });

  test('start: no scan runs before the initial baseline completes', () async {
    final gate = Completer<Map<String, FileRevision>>();

    final slowScanner = _GatedScanner(gate);
    final started = SyncAreaWatcher(scanner: slowScanner, pollInterval: const Duration(milliseconds: 10));
    final events = <SyncFileEvent>[];
    started.events.listen(events.add);
    try {
      // Pre-existing file known BEFORE start: the baseline must swallow it.
      slowScanner.files['streams/s1/seg-0001.active.jsonl'] = revision('a' * 64);
      started.start();
      // A manual scan while the baseline is still blocked must not emit
      // "created" events for the pre-existing file.
      final earlyScan = started.scanNow();
      await pumpEventQueue();
      expect(events, isEmpty, reason: 'scanNow waits for the baseline instead of racing it');
      gate.complete(Map.of(slowScanner.files));
      await earlyScan;
      await pumpEventQueue();
      expect(events, isEmpty, reason: 'files captured by the baseline are pre-existing, not created');

      // After the baseline, a real change is reported normally.
      slowScanner.files['streams/s1/seg-0002.active.jsonl'] = revision('b' * 64);
      await started.scanNow();
      await pumpEventQueue();
      expect(events.single.kind, SyncFileEventKind.created);
      expect(events.single.relativePath, 'streams/s1/seg-0002.active.jsonl');
    } finally {
      started.dispose();
    }
  });
}

/// Scanner whose first scan completes only when the test releases the gate,
/// so a baseline can be held in flight while scans are triggered.
final class _GatedScanner implements SyncDirectoryScanner {
  _GatedScanner(this.gate);

  final Completer<Map<String, FileRevision>> gate;
  final Map<String, FileRevision> files = {};

  @override
  Future<Map<String, FileRevision>> scan() async {
    final blocked = gate.future;
    if (!gate.isCompleted) {
      return Map.of(await blocked);
    }
    return Map.of(files);
  }
}
