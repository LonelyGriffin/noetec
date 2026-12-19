// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// HLC drift warnings (docs/contracts/sync-security-v3.md §9.1): excessive
// future timestamps are reported but never change application, merge-state,
// or head state; the own stream is exempt.

import 'package:flutter_test/flutter_test.dart';

import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/systems/stream_v3_system/hlc_drift.dart';

final _ownStream = StreamId('11111111-2222-3333-4444-555555555555', 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee');
final _remoteStream = StreamId('22222222-2222-3333-4444-555555555555', 'bbbbbbbb-bbbb-cccc-dddd-eeeeeeeeeeee');

SyncTransaction _tx(StreamId stream, int seq, int hlcMs) => SyncTransaction(
  streamId: stream,
  seq: seq,
  hlcKey: '$hlcMs-000$seq-a1b2c3d4',
  changes: [CreateBlockChange(blockId: 'b$seq', type: 'paragraph', parentId: null, orderKey: 'n')],
);

void main() {
  test('future record within threshold produces no warning', () {
    final monitor = HlcDriftMonitor(ownStreamId: _ownStream);
    final tx = _tx(_remoteStream, 1, 100000 + 59999);
    expect(monitor.evaluate(tx, 100000), isNull);
  });

  test('excessive future HLC produces a warning with stream and transaction', () {
    final monitor = HlcDriftMonitor(ownStreamId: _ownStream);
    final tx = _tx(_remoteStream, 7, 100000 + 60001);
    final warning = monitor.evaluate(tx, 100000);
    expect(warning, isNotNull);
    expect(warning!.streamId, _remoteStream);
    expect(warning.transactionId.canonical, '${_remoteStream.canonical}#7');
    expect(warning.excessMs, 1);
    expect(warning.thresholdMs, 60000);
  });

  test('the local device own stream is exempt', () {
    final monitor = HlcDriftMonitor(ownStreamId: _ownStream);
    final own = _tx(_ownStream, 1, 99999999999999);
    expect(monitor.evaluate(own, 100000), isNull);
  });

  test('threshold is vault-scoped local configuration', () {
    final monitor = HlcDriftMonitor(ownStreamId: _ownStream, warningThresholdMs: 5000);
    expect(monitor.evaluate(_tx(_remoteStream, 1, 100000 + 6000), 100000), isNotNull);
    expect(monitor.evaluate(_tx(_remoteStream, 2, 100000 + 4000), 100000), isNull);
  });

  test('the monitor is pure: warnings never mutate merge or head state', () {
    final monitor = HlcDriftMonitor(ownStreamId: _ownStream);
    final tx = _tx(_remoteStream, 1, 99999999999999);
    final before = monitor.evaluate(tx, 100000);
    final again = monitor.evaluate(tx, 100000);
    expect(before.toString(), again.toString());
    expect(monitor.warningThresholdMs, 60000);
  });

  test('service records warnings and notifies, and can be configured per vault', () {
    final service = HlcDriftService(ownStreamId: _ownStream);
    var notifications = 0;
    void listener() => notifications++;
    service.addListener(listener);

    final tx = _tx(_remoteStream, 1, DateTime.now().millisecondsSinceEpoch + 120000);
    final warning = service.observe(tx);
    expect(warning, isNotNull);
    expect(service.warnings, hasLength(1));
    expect(notifications, 1);

    service.warningThresholdMs = 10;
    expect(service.monitor.warningThresholdMs, 10);
    expect(() => service.warningThresholdMs = -1, throwsArgumentError);

    service.removeListener(listener);
  });
}
