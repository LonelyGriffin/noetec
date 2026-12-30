// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:command_it/command_it.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:noetec/service/onboarding_service.dart';
import 'package:noetec/systems/registry_system/registry_models.dart';
import 'package:noetec/systems/user_device_system/user_device_controller.dart';
import 'package:noetec/systems/vault/vault_system.dart';
import 'package:watch_it/watch_it.dart';

/// The settings panel: vault switching plus the user & device management UI.
///
/// The panel is a pure view over [UserDeviceController]: it watches the
/// [UserDeviceController.state] notifier and routes user actions through the
/// controller's commands. The identity seed is shown only on explicit user
/// action and never stored in widget state or the controller.
class SettingsPanel extends WatchingStatefulWidget {
  const SettingsPanel({super.key});

  @override
  State<SettingsPanel> createState() => _SettingsPanelState();
}

class _SettingsPanelState extends State<SettingsPanel> {
  late final VaultSystem _vaultSystem;
  bool _refreshScheduled = false;

  @override
  void initState() {
    super.initState();
    _vaultSystem = di<VaultSystem>();
    _vaultSystem.currentVault.addListener(_scheduleRefresh);
    _scheduleRefresh();
  }

  @override
  void dispose() {
    _vaultSystem.currentVault.removeListener(_scheduleRefresh);
    super.dispose();
  }

  void _scheduleRefresh() {
    if (_refreshScheduled) return;
    _refreshScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _refreshScheduled = false;
      if (!mounted) return;
      final controller = di<UserDeviceController>();
      if (controller.state.value == null && !controller.refreshCommand.isRunning.value) {
        controller.refreshCommand.run();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final controller = di<UserDeviceController>();
    final snapshot = watchValue<UserDeviceController, UserDeviceSnapshot?>((c) => c.state);

    _registerErrorHandlers(context, controller);

    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Settings', style: Theme.of(context).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600)),
          const SizedBox(height: 16),
          OutlinedButton.icon(onPressed: () => di<VaultSystem>().closeVaultCommand.run(), icon: const Icon(Icons.folder_open), label: const Text('Open Another Vault')),
          const SizedBox(height: 24),
          if (snapshot == null)
            const Expanded(child: Center(child: CircularProgressIndicator()))
          else
            Expanded(
              // The panel's content is variable (identity setup, users, devices)
              // and can exceed the available height; scroll it instead of
              // letting it overflow.
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (snapshot.operator == null) ...[_IdentitySection(controller: controller), const SizedBox(height: 20)],
                    _DeviceSection(controller: controller, snapshot: snapshot),
                    const SizedBox(height: 20),
                    _UsersSection(controller: controller, snapshot: snapshot),
                    const SizedBox(height: 8),
                    _DevicesSection(controller: controller, snapshot: snapshot),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// Wires every command's `.errors` to a snackbar with a short,
  /// user-presentable message ([UserDeviceError.message]).
  void _registerErrorHandlers(BuildContext context, UserDeviceController controller) {
    _onCommandError<UserDeviceController, ({String participantName})?>(context, (c) => c.createInvitationCommand.errors);
    _onCommandError<UserDeviceController, String?>(context, (c) => c.cancelInvitationCommand.errors);
    _onCommandError<UserDeviceController, String?>(context, (c) => c.confirmInvitationCommand.errors);
    _onCommandError<UserDeviceController, ({String payload, String userName})?>(context, (c) => c.joinInvitationCommand.errors);
    _onCommandError<UserDeviceController, String?>(context, (c) => c.revokeUserCommand.errors);
    _onCommandError<UserDeviceController, String?>(context, (c) => c.revokeDeviceCommand.errors);
    _onCommandError<UserDeviceController, String?>(context, (c) => c.renameDeviceCommand.errors);
    _onCommandError<UserDeviceController, ({String mnemonic, String? deviceName})?>(context, (c) => c.restoreIdentityCommand.errors);
  }

  void _onCommandError<T extends Object, P>(BuildContext context, ValueListenable<CommandError<P>?> Function(T) select) {
    registerHandler<T, CommandError<P>?>(
      select: select,
      handler: (context, error, cancel) {
        if (error == null) return;
        final message = error.error is UserDeviceError ? (error.error as UserDeviceError).message : 'Something went wrong. Please try again.';
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
      },
    );
  }
}

/// A one-time display of the 24-word recovery seed (openspec/reference/sync-security-v3.md §3.3).
///
/// Shared by the "show seed on demand" action and the one-time backup shown
/// after a fresh identity is created. The seed is only ever passed in by the
/// caller and never stored in the widget tree or the controller's state.
class SeedRevealDialog extends StatelessWidget {
  const SeedRevealDialog({super.key, required this.seed});

  final String seed;

  @override
  Widget build(BuildContext context) {
    final messenger = ScaffoldMessenger.of(context);
    return AlertDialog(
      title: const Text('Recovery seed'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('Write these 24 words down and store them safely. They are the only backup of your identity — anyone with this seed can restore your identity.'),
          const SizedBox(height: 12),
          SelectableText(seed, style: const TextStyle(fontFamily: 'monospace')),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Close')),
        FilledButton(
          onPressed: () async {
            // Copying the seed to the clipboard is an explicit user action;
            // the dialog stays open so the user can close it deliberately.
            await Clipboard.setData(ClipboardData(text: seed));
            messenger.showSnackBar(const SnackBar(content: Text('Seed copied to clipboard')));
          },
          child: const Text('Copy'),
        ),
      ],
    );
  }
}

/// The "Your identity" area, shown only while the open vault has no local
/// identity (the operator is `null`). Under openspec/reference/sync-security-v3.md §2/§3.1 the
/// owner is established when the vault is created, so a vault without an
/// established owner is not a reachable state and no "become the owner"
/// bootstrap affordance exists. The identity actions offered here:
///
/// - restoring an already-authorized user's identity from their 24-word seed
///   (§3.3 authorized recovery) — e.g. a fresh device of an owned vault;
/// - joining the vault through a trusted invitation (§3.2 steps 2–3/5) — a
///   new participant device that received an invitation payload from the
///   owner out-of-band.
///
/// The user/device management sections below are always rendered; without a
/// local identity they simply show no operator and the owner-only actions.
class _IdentitySection extends WatchingWidget {
  const _IdentitySection({required this.controller});

  final UserDeviceController controller;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    // Only reached when the local identity is absent (the section is hidden
    // otherwise). In that state the vault has an owner this device can
    // re-join via its seed (restore) or join via a trusted invitation.
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const _SectionTitle(icon: Icons.key, title: 'Your identity'),
        Card(
          margin: const EdgeInsets.only(top: 8),
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'No identity is set up for this device in this vault yet. Restore your identity or join with an invitation to manage users and devices.',
                  style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    FilledButton.icon(
                      icon: const Icon(Icons.restore, size: 18),
                      label: const Text('Restore from recovery seed'),
                      onPressed: () => showDialog<void>(
                        context: context,
                        builder: (dialogContext) => _RestoreSeedDialog(controller: controller),
                      ),
                    ),
                    OutlinedButton.icon(
                      icon: const Icon(Icons.mail_outline, size: 18),
                      label: const Text('Join via invitation'),
                      onPressed: () => showDialog<void>(
                        context: context,
                        builder: (dialogContext) => _JoinInvitationDialog(controller: controller),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

/// The "restore from seed" dialog. Collects the 24-word BIP39 mnemonic (and an
/// optional device name) and runs the
/// [UserDeviceController.restoreIdentityCommand]. The derived identity key is
/// deterministic; the registry matches it to the user in `users.json`.
class _RestoreSeedDialog extends StatefulWidget {
  const _RestoreSeedDialog({required this.controller});

  final UserDeviceController controller;

  @override
  State<_RestoreSeedDialog> createState() => _RestoreSeedDialogState();
}

class _RestoreSeedDialogState extends State<_RestoreSeedDialog> {
  final _mnemonicController = TextEditingController();
  final _deviceController = TextEditingController();
  bool _invalid = false;

  @override
  void dispose() {
    _mnemonicController.dispose();
    _deviceController.dispose();
    super.dispose();
  }

  bool _looksLikeSeed(String value) {
    final words = value.trim().split(RegExp(r'\s+'));
    return words.length == 24;
  }

  void _submit() {
    final mnemonic = _mnemonicController.text.trim();
    if (!_looksLikeSeed(mnemonic)) {
      setState(() => _invalid = true);
      return;
    }
    final deviceName = _deviceController.text.trim();
    Navigator.of(context).pop();
    widget.controller.restoreIdentityCommand.run((mnemonic: mnemonic, deviceName: deviceName.isEmpty ? null : deviceName));
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Restore from recovery seed'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: _mnemonicController,
            autofocus: true,
            maxLines: 3,
            decoration: InputDecoration(
              labelText: 'Recovery seed (24 words)',
              hintText: '24 space-separated words',
              errorText: _invalid ? 'Enter the 24-word recovery seed' : null,
            ),
            onSubmitted: (_) => _submit(),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _deviceController,
            decoration: const InputDecoration(labelText: 'Device name (optional)', hintText: 'e.g. My Laptop'),
          ),
          const SizedBox(height: 4),
          Text(
            'The recovery seed is the backup you saved when the identity was created. It re-derives the identity key and re-binds this device.',
            style: Theme.of(context).textTheme.bodySmall?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
          ),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
        FilledButton(onPressed: _submit, child: const Text('Restore')),
      ],
    );
  }
}

/// The "join via invitation" dialog (openspec/reference/sync-security-v3.md §3.2 steps 2–3/5, the
/// participant side). Collects the invitation payload received out-of-band
/// from the owner and the participant's display name, runs
/// [UserDeviceController.joinInvitationCommand], and reveals the resulting
/// join request for delivery back to the owner. The owner key binding is
/// established locally from the payload — never from the shared folder.
class _JoinInvitationDialog extends StatefulWidget {
  const _JoinInvitationDialog({required this.controller});

  final UserDeviceController controller;

  @override
  State<_JoinInvitationDialog> createState() => _JoinInvitationDialogState();
}

class _JoinInvitationDialogState extends State<_JoinInvitationDialog> {
  final _payloadController = TextEditingController();
  final _nameController = TextEditingController();

  @override
  void dispose() {
    _payloadController.dispose();
    _nameController.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final payload = _payloadController.text.trim();
    final name = _nameController.text.trim();
    if (payload.isEmpty || name.isEmpty) return;
    try {
      final request = await widget.controller.joinInvitationCommand.runAsync((payload: payload, userName: name));
      if (!mounted || request == null) return;
      await showDialog<void>(
        context: context,
        builder: (_) => _JoinRequestRevealDialog(userName: name, requestPayload: request),
      );
      if (!mounted) return;
      Navigator.of(context).pop();
    } catch (_) {
      // Already surfaced as a snackbar by the panel's error handler.
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Join via invitation'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: _payloadController,
            autofocus: true,
            maxLines: 3,
            decoration: const InputDecoration(labelText: 'Invitation', hintText: 'Paste the invitation the owner sent you'),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _nameController,
            decoration: const InputDecoration(labelText: 'Your name', hintText: 'e.g. Alice'),
            onSubmitted: (_) => _submit(),
          ),
          const SizedBox(height: 4),
          Text(
            'The invitation establishes this vault\'s owner key on this device and creates your identity. The owner confirms you before you get access.',
            style: Theme.of(context).textTheme.bodySmall?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
          ),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
        FilledButton(onPressed: _submit, child: const Text('Join')),
      ],
    );
  }
}

/// The owner-side confirmation dialog (openspec/reference/sync-security-v3.md §3.2 step 4): the
/// owner pastes the participant's join request; the controller verifies the
/// pending invitation, the secret, and the key-possession proof before the
/// service publishes the signed authorization.
class _ConfirmInvitationDialog extends StatefulWidget {
  const _ConfirmInvitationDialog({required this.controller, required this.invitation});

  final UserDeviceController controller;
  final InvitationSummary invitation;

  @override
  State<_ConfirmInvitationDialog> createState() => _ConfirmInvitationDialogState();
}

class _ConfirmInvitationDialogState extends State<_ConfirmInvitationDialog> {
  final _requestController = TextEditingController();

  @override
  void dispose() {
    _requestController.dispose();
    super.dispose();
  }

  void _submit() {
    final request = _requestController.text.trim();
    if (request.isEmpty) return;
    Navigator.of(context).pop();
    widget.controller.confirmInvitationCommand.run(request);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text('Confirm ${widget.invitation.participantName}'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: _requestController,
            autofocus: true,
            maxLines: 3,
            decoration: const InputDecoration(labelText: 'Join request', hintText: "Paste the participant's join request"),
          ),
          const SizedBox(height: 4),
          Text(
            'The join request proves the participant holds the private key for the public key they present. Confirming publishes their signed authorization.',
            style: Theme.of(context).textTheme.bodySmall?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
          ),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
        FilledButton(onPressed: _submit, child: const Text('Confirm')),
      ],
    );
  }
}

/// A pending-invitation row in the users section.
class _InvitationTile extends StatelessWidget {
  const _InvitationTile({required this.invitation, required this.onConfirm, required this.onCancel});

  final InvitationSummary invitation;
  final VoidCallback onConfirm;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 4),
      child: ListTile(
        dense: true,
        leading: Icon(Icons.mail_outline, color: theme.colorScheme.primary),
        title: Text('${invitation.participantName} (invited)', overflow: TextOverflow.ellipsis),
        subtitle: Text('Awaiting join request', style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            IconButton(icon: const Icon(Icons.how_to_reg_outlined, size: 18), tooltip: 'Confirm join request', onPressed: onConfirm),
            IconButton(icon: const Icon(Icons.cancel_outlined, size: 18), tooltip: 'Cancel invitation', onPressed: onCancel),
          ],
        ),
      ),
    );
  }
}

/// A one-time display of the participant's join request (sync-security-v3
/// §3.2 step 3: the vault-specific public key plus the proof of possession)
/// for out-of-band delivery back to the owner. Shown immediately and never
/// stored.
class _JoinRequestRevealDialog extends StatelessWidget {
  const _JoinRequestRevealDialog({required this.userName, required this.requestPayload});

  final String userName;
  final String requestPayload;

  @override
  Widget build(BuildContext context) {
    final messenger = ScaffoldMessenger.of(context);
    return AlertDialog(
      title: const Text('Join request'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Send this join request to the owner of the vault. They confirm it before $userName can participate.'),
          const SizedBox(height: 12),
          SelectableText(requestPayload, style: const TextStyle(fontFamily: 'monospace')),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Close')),
        FilledButton(
          onPressed: () async {
            await Clipboard.setData(ClipboardData(text: requestPayload));
            messenger.showSnackBar(const SnackBar(content: Text('Join request copied to clipboard')));
          },
          child: const Text('Copy'),
        ),
      ],
    );
  }
}

/// The "this device" area: name, public key, and the rename + show-seed
/// actions.
class _DeviceSection extends WatchingWidget {
  const _DeviceSection({required this.controller, required this.snapshot});

  final UserDeviceController controller;
  final UserDeviceSnapshot snapshot;

  @override
  Widget build(BuildContext context) {
    final device = snapshot.device;
    final theme = Theme.of(context);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const _SectionTitle(icon: Icons.desktop_windows_outlined, title: 'This device'),
        if (device == null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            child: Text('No device yet', style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
          )
        else
          Card(
            margin: const EdgeInsets.only(top: 8),
            child: Padding(
              padding: const EdgeInsets.all(8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          device.name,
                          style: theme.textTheme.bodyLarge?.copyWith(fontWeight: FontWeight.w600),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      IconButton(icon: const Icon(Icons.edit, size: 18), tooltip: 'Rename device', onPressed: () => _renameDevice(context)),
                    ],
                  ),
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: OutlinedButton.icon(onPressed: () => _showSeed(context), icon: const Icon(Icons.key, size: 18), label: const Text('Show recovery seed')),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }

  void _renameDevice(BuildContext context) {
    showDialog<void>(
      context: context,
      builder: (dialogContext) => _DeviceRenameDialog(controller: controller, currentName: snapshot.device!.name),
    );
  }

  void _showSeed(BuildContext context) async {
    try {
      final seed = await controller.showSeed();
      if (seed == null || !context.mounted) return;
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => SeedRevealDialog(seed: seed),
      );
    } on Object catch (error) {
      if (!context.mounted) return;
      final message = error is UserDeviceError ? error.message : 'Could not load the recovery seed.';
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
    }
  }
}

/// The "Users" area: the user list from `users.json`, with add/revoke.
class _UsersSection extends StatefulWidget {
  const _UsersSection({required this.controller, required this.snapshot});

  final UserDeviceController controller;
  final UserDeviceSnapshot snapshot;

  @override
  State<_UsersSection> createState() => _UsersSectionState();
}

class _UsersSectionState extends State<_UsersSection> {
  final Set<String> _revealed = {};

  void _toggleRevealed(String userId) {
    setState(() {
      if (!_revealed.add(userId)) {
        _revealed.remove(userId);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final users = widget.snapshot.users;
    final isOwner = widget.controller.isOperatorOwner;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Expanded(
              child: _SectionTitle(icon: Icons.people_outline, title: 'Users'),
            ),
            if (isOwner) IconButton(icon: const Icon(Icons.person_add_alt_1_outlined, size: 18), tooltip: 'Add user', onPressed: () => _inviteUser(context)),
          ],
        ),
        if (users == null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            child: Text('No user registry yet', style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
          )
        else
          for (final user in users.users)
            _UserTile(
              user: user,
              isOwner: user.userId == users.ownerUserId,
              canRevoke: isOwner,
              isRevealed: _revealed.contains(user.userId),
              onToggleRevealed: () => _toggleRevealed(user.userId),
              onRevoke: () => _revokeUser(context, user),
            ),
        // Pending invitations (§3.2 step 1): awaiting the participant's join
        // request. Used/cancelled ones stay in the local store but are not
        // actionable, so only pending ones render.
        for (final invitation in widget.snapshot.invitations)
          if (invitation.status == 'pending')
            _InvitationTile(invitation: invitation, onConfirm: () => _confirmInvitation(context, invitation), onCancel: () => _cancelInvitation(context, invitation)),
      ],
    );
  }

  void _inviteUser(BuildContext context) {
    showDialog<void>(
      context: context,
      builder: (dialogContext) => _InviteUserDialog(controller: widget.controller),
    );
  }

  void _confirmInvitation(BuildContext context, InvitationSummary invitation) {
    showDialog<void>(
      context: context,
      builder: (dialogContext) => _ConfirmInvitationDialog(controller: widget.controller, invitation: invitation),
    );
  }

  void _cancelInvitation(BuildContext context, InvitationSummary invitation) {
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Cancel invitation'),
        content: Text('Cancel the invitation for ${invitation.participantName}? A cancelled invitation cannot be used to join.'),
        actions: [
          TextButton(onPressed: () => Navigator.of(dialogContext).pop(), child: const Text('Keep')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Theme.of(context).colorScheme.error, foregroundColor: Theme.of(context).colorScheme.onError),
            onPressed: () {
              Navigator.of(dialogContext).pop();
              widget.controller.cancelInvitationCommand.run(invitation.id);
            },
            child: const Text('Cancel invitation'),
          ),
        ],
      ),
    );
  }

  void _revokeUser(BuildContext context, UserRecord user) {
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Revoke user'),
        content: Text('Revoke ${user.name} (${user.userId})? Their devices will lose access to the vault.'),
        actions: [
          TextButton(onPressed: () => Navigator.of(dialogContext).pop(), child: const Text('Cancel')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Theme.of(context).colorScheme.error, foregroundColor: Theme.of(context).colorScheme.onError),
            onPressed: () {
              Navigator.of(dialogContext).pop();
              widget.controller.revokeUserCommand.run(user.userId);
            },
            child: const Text('Revoke'),
          ),
        ],
      ),
    );
  }
}

/// The "Devices" area: the operator's device list from the device registry.
class _DevicesSection extends StatefulWidget {
  const _DevicesSection({required this.controller, required this.snapshot});

  final UserDeviceController controller;
  final UserDeviceSnapshot snapshot;

  @override
  State<_DevicesSection> createState() => _DevicesSectionState();
}

class _DevicesSectionState extends State<_DevicesSection> {
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final operator = widget.snapshot.operator;
    final registry = widget.snapshot.devices;
    final localDeviceUuid = widget.snapshot.device?.uuid;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const _SectionTitle(icon: Icons.devices_other, title: 'Devices'),
        if (operator == null || registry == null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            child: Text('No device registry yet', style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
          )
        else ...[
          const SizedBox(height: 8),
          for (final device in registry.devices) _DeviceTile(device: device, isLocal: device.deviceId == localDeviceUuid, onRevoke: () => _revokeDevice(context, device)),
        ],
      ],
    );
  }

  void _revokeDevice(BuildContext context, DeviceRecord device) {
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Revoke device'),
        content: Text('Revoke "${device.name}" (${device.deviceId})? This device will lose access to the vault.'),
        actions: [
          TextButton(onPressed: () => Navigator.of(dialogContext).pop(), child: const Text('Cancel')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Theme.of(context).colorScheme.error, foregroundColor: Theme.of(context).colorScheme.onError),
            onPressed: () {
              Navigator.of(dialogContext).pop();
              widget.controller.revokeDeviceCommand.run(device.deviceId);
            },
            child: const Text('Revoke'),
          ),
        ],
      ),
    );
  }
}

/// A section header (icon + title).
class _SectionTitle extends StatelessWidget {
  const _SectionTitle({required this.icon, required this.title});

  final IconData icon;
  final String title;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        children: [
          Icon(icon, size: 18, color: theme.colorScheme.primary),
          const SizedBox(width: 6),
          Text(title, style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600)),
        ],
      ),
    );
  }
}

/// A user row in the user list.
class _UserTile extends StatelessWidget {
  const _UserTile({required this.user, required this.isOwner, required this.canRevoke, required this.isRevealed, required this.onToggleRevealed, required this.onRevoke});

  final UserRecord user;
  final bool isOwner;
  final bool canRevoke;
  final bool isRevealed;
  final VoidCallback onToggleRevealed;
  final VoidCallback onRevoke;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ListTile(
            dense: true,
            leading: Icon(isOwner ? Icons.shield_outlined : Icons.person_outline, color: theme.colorScheme.primary),
            title: Text(user.name, overflow: TextOverflow.ellipsis),
            subtitle: Text(
              user.userId,
              style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
              overflow: TextOverflow.ellipsis,
            ),
            isThreeLine: true,
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (isOwner) const _RoleBadge(label: 'owner'),
                if (canRevoke) IconButton(icon: const Icon(Icons.person_remove_alt_1_outlined, size: 18), tooltip: 'Revoke user', onPressed: onRevoke),
              ],
            ),
          ),
          if (!user.isRemoved)
            _KeyRow(publicKey: user.publicKey, label: 'Public key', revealed: isRevealed, onToggleReveal: onToggleRevealed)
          else
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text('Revoked', style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.error)),
            ),
        ],
      ),
    );
  }
}

/// A device row in the operator's device list.
class _DeviceTile extends StatelessWidget {
  const _DeviceTile({required this.device, required this.isLocal, required this.onRevoke});

  final DeviceRecord device;
  final bool isLocal;
  final VoidCallback onRevoke;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ListTile(
            dense: true,
            leading: Icon(isLocal ? Icons.desktop_windows_outlined : Icons.tablet_mac_outlined, color: theme.colorScheme.primary),
            title: Text(device.name, overflow: TextOverflow.ellipsis),
            subtitle: Text(
              device.deviceId,
              style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
              overflow: TextOverflow.ellipsis,
            ),
            isThreeLine: true,
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (isLocal) const _RoleBadge(label: 'this device'),
                if (!device.isRemoved) IconButton(icon: const Icon(Icons.delete_outline, size: 18), tooltip: 'Revoke device', onPressed: onRevoke),
              ],
            ),
          ),
          if (device.isRemoved)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text('Revoked', style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.error)),
            ),
        ],
      ),
    );
  }
}

/// A short pill badge (e.g. "owner", "this device").
class _RoleBadge extends StatelessWidget {
  const _RoleBadge({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(color: theme.colorScheme.primary.withValues(alpha: 0.12), borderRadius: BorderRadius.circular(6)),
      child: Text(label, style: theme.textTheme.labelSmall?.copyWith(color: theme.colorScheme.primary)),
    );
  }
}

/// A truncated key display with an optional reveal toggle.
///
/// Keys are public material, but the truncated default keeps the panel
/// readable; revealing is an explicit user action.
class _KeyRow extends StatelessWidget {
  const _KeyRow({required this.publicKey, required this.label, this.revealed = false, this.onToggleReveal});

  final String? publicKey;
  final String label;
  final bool revealed;
  final VoidCallback? onToggleReveal;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final value = publicKey;
    if (value == null || value.isEmpty) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
        child: Text('$label: —', style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
      );
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 8, 8),
      child: Row(
        children: [
          Expanded(
            child: Text(
              value.length > 24 && !revealed ? '…${_middle(value)}…' : value,
              style: theme.textTheme.bodySmall?.copyWith(fontFamily: 'monospace'),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (onToggleReveal != null)
            IconButton(
              icon: Icon(revealed ? Icons.visibility_off_outlined : Icons.visibility_outlined, size: 16),
              tooltip: revealed ? 'Hide key' : 'Show key',
              onPressed: onToggleReveal,
            ),
        ],
      ),
    );
  }

  static String _middle(String value) {
    const keep = 8;
    if (value.length <= keep * 2 + 1) return value;
    return '${value.substring(0, keep)}…${value.substring(value.length - keep)}';
  }
}

/// The "invite a user" dialog (openspec/reference/sync-security-v3.md §3.2 step 1): the owner
/// creates an individual invitation for one participant. The invitation is
/// returned for out-of-band delivery to the participant (copy/paste or any
/// other channel — §3.2 leaves the transport implementation-defined); it
/// alone does not authorize participation, so there is deliberately no
/// bare-public-key form here.
class _InviteUserDialog extends StatefulWidget {
  const _InviteUserDialog({required this.controller});

  final UserDeviceController controller;

  @override
  State<_InviteUserDialog> createState() => _InviteUserDialogState();
}

class _InviteUserDialogState extends State<_InviteUserDialog> {
  final _nameController = TextEditingController();

  @override
  void dispose() {
    _nameController.dispose();
    super.dispose();
  }

  /// Creates the invitation and reveals its payload for one-time delivery.
  /// The command is awaited ([Command.runAsync]) so the [UserInvitation] is
  /// returned directly; the payload is then shown on the root navigator,
  /// which stays valid after this dialog pops. Errors are surfaced by the
  /// panel's error snackbar (registered on the command's `.errors`), so the
  /// rethrow here is swallowed.
  Future<void> _submit() async {
    final name = _nameController.text.trim();
    if (name.isEmpty) return;
    try {
      final invitation = await widget.controller.createInvitationCommand.runAsync((participantName: name));
      if (!mounted || invitation == null) return;
      await showDialog<void>(
        context: context,
        builder: (_) => _InvitationRevealDialog(invitation: invitation),
      );
      if (!mounted) return;
      Navigator.of(context).pop();
    } catch (_) {
      // Already surfaced as a snackbar by the panel's error handler.
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Invite user'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: _nameController,
            autofocus: true,
            decoration: const InputDecoration(labelText: 'Name', hintText: 'e.g. Alice'),
            onSubmitted: (_) => _submit(),
          ),
          const SizedBox(height: 4),
          Text(
            'Create an individual invitation and send it to the participant. Joining still requires them to prove their key and your confirmation before they get access.',
            style: Theme.of(context).textTheme.bodySmall?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
          ),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
        // Always enabled; an empty name is a no-op in [_submit] (the
        // controller text is not reactive, so gating `onPressed` on it would
        // leave the button dead until an unrelated rebuild).
        FilledButton(onPressed: _submit, child: const Text('Invite user')),
      ],
    );
  }
}

/// A one-time display of a created invitation's payload for out-of-band
/// delivery to the participant (openspec/reference/sync-security-v3.md §3.2; the transport is
/// implementation-defined — copying to the clipboard is offered, no QR is
/// imposed). The payload is only ever passed in by the caller and never
/// stored in the widget tree or the controller's state.
class _InvitationRevealDialog extends StatelessWidget {
  const _InvitationRevealDialog({required this.invitation});

  final OwnerInvitation invitation;

  @override
  Widget build(BuildContext context) {
    final messenger = ScaffoldMessenger.of(context);
    return AlertDialog(
      title: const Text('Invitation created'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Send this invitation to ${invitation.participantName}. It alone does not grant access — you confirm their key before they can participate.'),
          const SizedBox(height: 12),
          SelectableText(invitation.payload, style: const TextStyle(fontFamily: 'monospace')),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Close')),
        FilledButton(
          onPressed: () async {
            // Copying the invitation to the clipboard is an explicit user
            // action; the dialog stays open so the user can close it
            // deliberately.
            await Clipboard.setData(ClipboardData(text: invitation.payload));
            messenger.showSnackBar(const SnackBar(content: Text('Invitation copied to clipboard')));
          },
          child: const Text('Copy'),
        ),
      ],
    );
  }
}

/// The "rename device" dialog.
class _DeviceRenameDialog extends StatefulWidget {
  const _DeviceRenameDialog({required this.controller, required this.currentName});

  final UserDeviceController controller;
  final String currentName;

  @override
  State<_DeviceRenameDialog> createState() => _DeviceRenameDialogState();
}

class _DeviceRenameDialogState extends State<_DeviceRenameDialog> {
  late final TextEditingController _controller = TextEditingController(text: widget.currentName);

  @override
  void initState() {
    super.initState();
    _controller.addListener(_onTextChanged);
  }

  void _onTextChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _controller.removeListener(_onTextChanged);
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final name = _controller.text.trim();
    if (name.isEmpty) return;
    Navigator.of(context).pop();
    widget.controller.renameDeviceCommand.run(name);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Rename device'),
      content: TextField(
        controller: _controller,
        autofocus: true,
        decoration: const InputDecoration(labelText: 'Device name', hintText: 'My Laptop'),
        onSubmitted: (_) => _submit(),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
        FilledButton(onPressed: _controller.text.trim().isEmpty ? null : _submit, child: const Text('Rename')),
      ],
    );
  }
}
