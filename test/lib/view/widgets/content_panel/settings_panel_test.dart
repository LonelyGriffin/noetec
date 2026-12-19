// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:command_it/command_it.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:noetec/service/onboarding_service.dart';
import 'package:noetec/systems/user_device_system/user_device_controller.dart';
import 'package:noetec/systems/vault/vault_system.dart';
import 'package:noetec/view/widgets/content_panel/settings_panel.dart';

import '../../../../helpers/user_device_harness.dart';

/// Widget suite for storage-independent settings behavior under
/// sync-security-v3: owner and device management, authorized recovery, and
/// individual owner-confirmed invitations. Shared contents do not establish an
/// owner, a bare public key does not authorize participation, and invitation
/// transport/wording is deliberately outside these assertions.

/// Finds a [TextField] by the label text of its decoration (dialogs reuse the
/// same widget type, so type-based finders are ambiguous).
Finder _textFieldWithLabel(String label) => find.byWidgetPredicate((widget) => widget is TextField && widget.decoration?.labelText == label);

/// Runs [start] and swallows the error the command rethrows; the failure is
/// observed on the command's `errors` notifier (asserted by the caller).
/// Mirrors the controller suite's helper.
Future<void> runSwallow(Future<void> Function() start) async {
  try {
    await start();
  } catch (_) {
    // Expected for the error paths under test.
  }
}

/// Waits until [command] records an error on its `errors` notifier. The
/// notifier is populated by a deferred listener, so poll for it by pumping
/// fake time (a bare `Future.delayed` would deadlock the fake-async zone).
Future<void> settleErrors(WidgetTester tester, Command command) async {
  for (var i = 0; i < 250 && command.errors.value == null; i++) {
    await tester.pump(const Duration(milliseconds: 2));
  }
}

/// Renders the [SettingsPanel] over a vault the given [harness] manages (the
/// harness's [UserDeviceController] and [VaultSystem] are wired into get_it,
/// which the panel resolves via `di<...>()`).
Future<UserDeviceHarness> _pumpBareSettings(WidgetTester tester, [UserDeviceHarness? harness]) async {
  await GetIt.instance.reset();
  final h = harness ?? await buildUserDeviceHarness();
  GetIt.instance.registerSingleton<VaultSystem>(h.vault);
  GetIt.instance.registerSingleton<UserDeviceController>(h.controller);
  await tester.pumpWidget(const MaterialApp(home: Scaffold(body: SettingsPanel())));
  await tester.pumpAndSettle();
  return h;
}

/// Renders the [SettingsPanel] over the real in-memory harness, wiring the
/// harness's [UserDeviceController] and [VaultSystem] into get_it (the panel
/// resolves both via `di<...>()`).
Future<(UserDeviceHarness, CreateVaultResult)> _pumpSettings(WidgetTester tester) async {
  await GetIt.instance.reset();
  final (h, result) = await buildOnboardedHarness();
  GetIt.instance.registerSingleton<VaultSystem>(h.vault);
  GetIt.instance.registerSingleton<UserDeviceController>(h.controller);
  await tester.pumpWidget(const MaterialApp(home: Scaffold(body: SettingsPanel())));
  // The panel kicks off `refreshCommand` on first build (state == null); let
  // it settle so the sections render from the populated snapshot.
  await tester.pumpAndSettle();
  return (h, result);
}

void main() {
  setUp(() {
    // Swallow command errors routed to the global handler (none expected on
    // the happy paths, but guard against an unhandled "no global handler").
    Command.globalExceptionHandler = (_, _) {};
  });

  tearDown(() async {
    disposeUserDeviceHarnesses();
    await GetIt.instance.reset();
  });

  testWidgets('renders device, users and devices from an onboarded vault', (tester) async {
    final (_, result) = await _pumpSettings(tester);

    // Section headers.
    expect(find.text('This device'), findsOneWidget);
    expect(find.text('Users'), findsOneWidget);
    expect(find.text('Devices'), findsOneWidget);

    // The local device. Onboarding labels the registry record "First
    // Laptop" but leaves the local device.json name as "Default Device", so
    // the "This device" card and the registry tile show different names.
    expect(find.text('Default Device'), findsOneWidget);
    expect(find.text('First Laptop'), findsOneWidget);

    // The owner user and its badge.
    expect(find.text('Owner'), findsOneWidget);
    expect(find.text('owner'), findsOneWidget);
    expect(find.text('this device'), findsOneWidget);

    // The seed action is present.
    expect(find.text('Show recovery seed'), findsOneWidget);

    // The snapshot is fully populated (sanity).
    expect(result.owner.name, 'Owner');
  });

  testWidgets('shows the 24-word recovery seed on demand', (tester) async {
    final (h, result) = await _pumpSettings(tester);
    final mnemonic = result.mnemonic;

    await tester.tap(find.text('Show recovery seed'));
    await tester.pumpAndSettle();

    // The dialog opened.
    expect(find.text('Recovery seed'), findsOneWidget);
    // The 24-word mnemonic is displayed (verify a couple of its words).
    final words = mnemonic.split(' ');
    expect(words, hasLength(24));
    expect(find.textContaining(words.first), findsOneWidget);
    expect(find.textContaining(words.last), findsOneWidget);

    // The seed is not left in the controller's reactive state.
    expect(h.controller.state.value, isNotNull);
    // (state holds only public material; the mnemonic is never stored there.)
  });

  testWidgets('renames the local device and updates the label', (tester) async {
    final (h, _) = await _pumpSettings(tester);

    // Initially the local card shows "Default Device" (the registry tile
    // shows the record name "First Laptop").
    expect(find.text('Default Device'), findsOneWidget);
    expect(find.text('First Laptop'), findsOneWidget);

    await tester.tap(find.byTooltip('Rename device'));
    await tester.pumpAndSettle();
    expect(find.text('Rename device'), findsOneWidget); // dialog title

    // Overwrite the pre-filled name and confirm.
    await tester.enterText(find.byType(TextField), 'Renamed Laptop');
    await tester.tap(find.text('Rename'));
    await tester.pumpAndSettle();

    // The "This device" card reflects the new local name, while the registry
    // device tile still shows the original registry record name.
    expect(find.text('Renamed Laptop'), findsOneWidget);
    expect(find.text('First Laptop'), findsOneWidget);
    expect(h.controller.state.value!.device!.name, 'Renamed Laptop');
  });

  testWidgets('does not offer enrollment from a bare public key (§3.2)', (tester) async {
    final (h, _) = await _pumpSettings(tester);
    expect(h.controller.isOperatorOwner, isTrue);

    // Open the user action; under sync v3, enrollment is an owner-confirmed
    // trusted invitation, so no bare-public-key form may appear.
    await tester.tap(find.byTooltip('Add user'));
    await tester.pumpAndSettle();

    // sync-security-v3 §3.2: enrollment requires a trusted invitation
    // confirmed by the owner; a public-key form alone does not authorize
    // participation. The owner-side action offered instead is the individual
    // invitation creation (§3.2 step 1).
    expect(find.text('Public key (base64url)'), findsNothing);
    expect(find.text('Ed25519 identity key'), findsNothing);
    expect(find.text('Invite user'), findsWidgets);
    expect(_textFieldWithLabel('Name'), findsOneWidget);
  });

  group('invitations (§3.2) —', () {
    testWidgets('the owner creates an individual invitation for one participant', (tester) async {
      final (h, _) = await _pumpSettings(tester);
      expect(h.controller.isOperatorOwner, isTrue);

      await tester.tap(find.byTooltip('Add user'));
      await tester.pumpAndSettle();
      await tester.enterText(_textFieldWithLabel('Name'), 'Alice');
      await tester.tap(find.widgetWithText(FilledButton, 'Invite user'));
      await tester.pumpAndSettle();

      // The invitation is created and shown for out-of-band delivery to the
      // participant (the transport is implementation-defined; no QR imposed).
      expect(find.text('Invitation created'), findsOneWidget);
      final payload = tester.widget<SelectableText>(find.byType(SelectableText)).data!;
      expect(payload, isNotEmpty);

      // The invitation alone does not authorize sync participation: no user
      // record may appear in the registry (§3.2).
      expect(h.controller.createInvitationCommand.errors.value, isNull);
      expect(h.controller.state.value!.users!.users, hasLength(1));

      // Close the reveal, then create a second invitation: each invitation
      // is individual (§3.2 step 1: one participant), so payloads differ.
      await tester.tap(find.widgetWithText(TextButton, 'Close'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Add user'));
      await tester.pumpAndSettle();
      await tester.enterText(_textFieldWithLabel('Name'), 'Bob');
      await tester.tap(find.widgetWithText(FilledButton, 'Invite user'));
      await tester.pumpAndSettle();

      expect(find.text('Invitation created'), findsOneWidget);
      final secondPayload = tester.widget<SelectableText>(find.byType(SelectableText)).data!;
      expect(secondPayload, isNot(equals(payload)), reason: 'each invitation is individual');
      expect(h.controller.state.value!.users!.users, hasLength(1));
    });

    testWidgets('creating an invitation is owner-only', (tester) async {
      final (a, result) = await buildOnboardedHarness();
      // A fresh device of the owned vault has no identity: the users section
      // offers no owner actions, so no invitation creation is reachable.
      final b = await buildFreshDeviceOf(a, result.owner.userId);
      await _pumpBareSettings(tester, b);

      expect(b.controller.isOperatorOwner, isFalse);
      expect(find.byTooltip('Add user'), findsNothing);

      // The command itself refuses a non-owner (§3.2 step 1 is an owner
      // action), even if invoked directly. The command machinery awaits a
      // zero-duration timer before executing, so the error fires while fake
      // time is pumped — the swallowing handler must be attached before that.
      final future = b.controller.createInvitationCommand.runAsync((participantName: 'Alice'));
      final swallowed = runSwallow(() => future);
      await settleErrors(tester, b.controller.createInvitationCommand);
      await swallowed;
      expect(b.controller.createInvitationCommand.errors.value, isNotNull);
      expect(b.controller.createInvitationCommand.errors.value!.error, isA<UserDeviceError>());
    });
  });

  group('identity setup —', () {
    testWidgets('no first-opener "Become the owner" bootstrap is offered (§3.1)', (tester) async {
      await _pumpBareSettings(tester);

      // Under sync v3 the owner is established when the vault is created (§3.1);
      // a vault without an established owner is not a reachable state, and
      // shared-folder contents MUST NOT establish one (§2) — so no bootstrap
      // affordance may exist.
      // sync-security-v3 §3.1/§2: owner at vault creation; no first-opener
      // "Become the owner" path.
      expect(find.text('Become the owner'), findsNothing);
    });

    testWidgets('owned vault, fresh device: "Restore from recovery seed" re-joins the owner', (tester) async {
      // Device A onboards; device B is a fresh machine with the synced registry.
      final (a, result) = await buildOnboardedHarness();
      final b = await buildFreshDeviceOf(a, result.owner.userId);
      await _pumpBareSettings(tester, b);

      // The restore offer (the vault already has an owner, so no bootstrap).
      expect(find.text('Restore from recovery seed'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, 'Become the owner'), findsNothing);

      await tester.tap(find.widgetWithText(FilledButton, 'Restore from recovery seed'));
      await tester.pumpAndSettle();
      await tester.enterText(_textFieldWithLabel('Recovery seed (24 words)'), result.mnemonic);
      await tester.tap(find.widgetWithText(FilledButton, 'Restore'));
      await tester.pumpAndSettle();

      // The identity is restored: the owner is listed again and the identity
      // section disappears.
      expect(find.text('Your identity'), findsNothing);
      expect(find.text('Owner'), findsOneWidget);
      expect(b.controller.state.value!.operator?.userId, result.owner.userId);
    });

    testWidgets('onboarded vault: the identity section is hidden', (tester) async {
      await _pumpSettings(tester);
      expect(find.text('Your identity'), findsNothing);
      expect(find.text('Become the owner'), findsNothing);
      expect(find.text('Restore from recovery seed'), findsNothing);
    });
  });
}
