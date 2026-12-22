// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/systems/vault/closing_event.dart';

void main() {
  group('ClosingEvent —', () {
    test('waitAll waits for every registered task even when an earlier one fails', () async {
      final event = ClosingEvent();
      final slow = Completer<void>();
      final completed = <String>[];

      event.waitFor(Future<void>.delayed(const Duration(milliseconds: 5), () => throw StateError('wal failed')));
      event.waitFor(slow.future.then((_) => completed.add('slow')));

      var allDone = false;
      final wait = event.waitAll().whenComplete(() => allDone = true);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(allDone, isFalse, reason: 'must not complete while a slow listener is still running');

      slow.complete();
      await expectLater(wait, throwsA(isA<StateError>()));
      expect(completed, ['slow']);
    });
  });
}
