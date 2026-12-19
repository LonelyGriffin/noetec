// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/service/per_vault_lock.dart';

void main() {
  group('PerVaultLock —', () {
    test('serializes actions on the same vault root, in registration order', () async {
      final lock = PerVaultLock();
      var inFlight = 0;
      var maxInFlight = 0;
      final executionOrder = <int>[];

      // A burst of callers with no awaits between the calls: every caller
      // registers its head synchronously before awaiting the predecessor, so
      // the actions must run strictly one at a time, in registration order.
      final futures = <Future<int>>[
        for (var i = 0; i < 8; i++)
          lock.run('/vault', () async {
            inFlight++;
            if (inFlight > maxInFlight) maxInFlight = inFlight;
            await Future<void>.delayed(Duration.zero);
            executionOrder.add(i);
            inFlight--;
            return i;
          }),
      ];
      final results = await Future.wait(futures);

      expect(results, List<int>.generate(8, (i) => i));
      expect(executionOrder, List<int>.generate(8, (i) => i), reason: 'head-first chaining must serialize in registration order');
      expect(maxInFlight, 1, reason: 'read-modify-write cycles must never overlap');
      expect(lock.debugHeadCount, 0, reason: 'a finished chain releases its map entry');
    });

    test('a failed action does not cascade into the next one', () async {
      final lock = PerVaultLock();
      final first = lock.run<String>('/vault', () async => throw StateError('boom'));
      final second = lock.run('/vault', () async => 'ok');

      await expectLater(first, throwsStateError);
      expect(await second, 'ok', reason: 'the predecessor failure is swallowed by the chain, not rethrown into the successor');
      expect(lock.debugHeadCount, 0, reason: 'a failed chain still releases its map entry');
    });

    test('different vault roots run concurrently', () async {
      final lock = PerVaultLock();
      var inFlight = 0;
      var maxInFlight = 0;

      Future<void> action() async {
        inFlight++;
        if (inFlight > maxInFlight) maxInFlight = inFlight;
        await Future<void>.delayed(const Duration(milliseconds: 5));
        inFlight--;
      }

      await Future.wait([lock.run('/a', action), lock.run('/b', action)]);

      expect(maxInFlight, 2, reason: 'serialization is per vault root only');
      expect(lock.debugHeadCount, 0);
    });

    test('keeps a single live head while a chain is in flight and releases it at the tail', () async {
      final lock = PerVaultLock();
      final gate = Completer<void>();

      final first = lock.run('/vault', () => gate.future);
      // The successor chains onto the same head: still one map entry for the
      // vault root while the chain is live.
      final second = lock.run('/vault', () async {});
      expect(lock.debugHeadCount, 1);

      gate.complete();
      await Future.wait([first, second]);
      expect(lock.debugHeadCount, 0, reason: 'the tail of the chain releases the entry');
    });

    test('sequential chains on many roots do not accumulate entries', () async {
      final lock = PerVaultLock();
      for (var i = 0; i < 20; i++) {
        await lock.run('/vault-$i', () async {});
      }
      expect(lock.debugHeadCount, 0, reason: 'the head map must not grow with the number of vault roots ever touched');
    });
  });
}
