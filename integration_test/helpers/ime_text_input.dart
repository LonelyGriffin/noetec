// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// Captures outgoing `SystemChannels.textInput` calls in [WidgetTester.testTextInput]
/// so [enterTextViaIme] can read the active client id and editing state.
/// Integration tests disable the binding's automatic registration because a
/// real engine is attached, so the test opts into the capture explicitly.
void registerImeCapture(WidgetTester tester) {
  if (!tester.testTextInput.isRegistered) {
    tester.testTextInput.register();
  }
}

/// Inserts [text] into the focused editor through a real
/// `TextInputClient.updateEditingStateWithDeltas` message on
/// [SystemChannels.textInput], replacing any selected range at the current
/// caret. Hardware key events alone only exercise framework shortcuts when the
/// production editor attaches a [DeltaTextInputClient].
Future<void> enterTextViaIme(WidgetTester tester, String text) async {
  registerImeCapture(tester);
  await tester.pump();
  final clientCall = tester.testTextInput.log.where((call) => call.method == 'TextInput.setClient').lastOrNull;
  if (clientCall == null) {
    throw StateError('No active TextInputClient: focus the editor before calling enterTextViaIme');
  }
  final clientId = (clientCall.arguments as List<dynamic>)[0] as int;
  final editingState = tester.testTextInput.editingState ?? const <String, dynamic>{};
  final oldText = editingState['text'] as String? ?? '';
  final base = editingState['selectionBase'] as int? ?? oldText.length;
  final extent = editingState['selectionExtent'] as int? ?? oldText.length;
  final start = (base <= extent ? base : extent).clamp(0, oldText.length);
  final end = (base <= extent ? extent : base).clamp(0, oldText.length);
  final caret = start + text.length;

  final completer = Completer<void>();
  await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    SystemChannels.textInput.name,
    SystemChannels.textInput.codec.encodeMethodCall(
      MethodCall('TextInputClient.updateEditingStateWithDeltas', [
        clientId,
        {
          'deltas': [
            {
              'oldText': oldText,
              'deltaText': text,
              'deltaStart': start,
              'deltaEnd': end,
              'selectionBase': caret,
              'selectionExtent': caret,
              'composingBase': -1,
              'composingExtent': -1,
            },
          ],
        },
      ]),
    ),
    (data) {
      if (data != null) {
        SystemChannels.textInput.codec.decodeEnvelope(data);
      }
      completer.complete();
    },
  );
  await completer.future;
  tester.testTextInput.editingState = TextEditingValue(
    text: oldText.replaceRange(start, end, text),
    selection: TextSelection.collapsed(offset: caret),
  ).toJSON();
  await tester.pump();
}
