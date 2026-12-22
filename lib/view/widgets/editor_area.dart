// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:noetec/entity/page/page.dart';
import 'package:noetec/systems/page_system/page_system.dart';
import 'package:noetec/systems/persistence_system/persistence_system.dart';
import 'package:noetec/systems/sync_v3_system/merge_state.dart';
import 'package:noetec/systems/sync_v3_system/vault_runtime_adapter.dart';
import 'package:noetec/view/widgets/editor/page_editor_widget.dart';
import 'package:watch_it/watch_it.dart';

class EditorArea extends WatchingWidget {
  const EditorArea({super.key});

  @override
  Widget build(BuildContext context) {
    final pageSystem = di<PageSystem>();
    watchValue<PageSystem, int>((s) => s.openPagesVersion);
    final pages = pageSystem.openPages.values.toList();
    final activePageId = watchValue<PageSystem, String?>((s) => s.activePageId);
    final theme = Theme.of(context);

    return Column(
      children: [
        const StorageRecoveryBanner(),
        if (pages.isNotEmpty) _EditorTabBar(pages: pages, activePageId: activePageId),
        Expanded(
          child: pages.isEmpty
              ? Center(
                  child: Text('Open a page to start editing', style: theme.textTheme.bodyLarge?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
                )
              : _EditorContent(activePageId: activePageId, pages: pages),
        ),
      ],
    );
  }
}

class _EditorTabBar extends StatelessWidget {
  const _EditorTabBar({required this.pages, required this.activePageId});

  final List<PageEntity> pages;
  final String? activePageId;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Container(
      height: 36,
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: theme.dividerColor)),
      ),
      child: ListView.builder(
        scrollDirection: Axis.horizontal,
        itemCount: pages.length,
        itemExtent: 160,
        itemBuilder: (context, index) {
          final page = pages[index];
          final isActive = page.id == activePageId;

          return Container(
            key: ValueKey('tab-${page.id}'),
            decoration: BoxDecoration(
              border: Border(right: BorderSide(color: theme.dividerColor)),
              color: isActive ? theme.colorScheme.surface : theme.colorScheme.surfaceContainerLowest,
            ),
            child: Row(
              children: [
                const SizedBox(width: 12),
                Expanded(
                  child: GestureDetector(
                    onTap: () => di<PageSystem>().setActivePage(page.id),
                    child: Text(
                      page.title,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        fontWeight: isActive ? FontWeight.w600 : null,
                        color: isActive ? theme.colorScheme.onSurface : theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ),
                ValueListenableBuilder<PageSaveInfo>(
                  valueListenable: di<PersistenceSystem>().saveStateOf(page.id),
                  // ignore: unnecessary_underscores
                  builder: (_, info, __) {
                    final isDirty = info.state != PageSaveState.clean;
                    return _TabCloseButton(pageId: page.id, isDirty: isDirty);
                  },
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

class _EditorContent extends StatelessWidget {
  const _EditorContent({required this.activePageId, required this.pages});

  final String? activePageId;
  final List<PageEntity> pages;

  @override
  Widget build(BuildContext context) {
    final activePage = pages.where((p) => p.id == activePageId).firstOrNull;

    if (activePage == null) {
      return const SizedBox.shrink();
    }

    return Column(
      children: [
        WalRecoveryBanner(pageId: activePage.id),
        ConflictBanner(pageId: activePage.id),
        Expanded(child: PageEditorWidget(pageId: activePage.id)),
      ],
    );
  }
}

/// Storage-runtime surfaces for the open vault:
/// - crash recovery in progress (a save reached the journal but its derived
///   state is not complete; it finishes automatically and is not clean yet);
/// - lost/unusable writer state: the ONLY legal continuation is an explicit
///   new device identity and a new stream (§10), never a silent recreate.
class StorageRecoveryBanner extends StatelessWidget {
  const StorageRecoveryBanner({super.key});

  @override
  Widget build(BuildContext context) {
    final sync = di<VaultRuntimeAdapter>();
    return Column(
      children: [
        ValueListenableBuilder<bool>(
          valueListenable: sync.recoveryPending,
          builder: (context, pending, _) {
            if (!pending) return const SizedBox.shrink();
            return const MaterialBanner(content: Text('Completing an interrupted save from the durable journal…'), actions: [SizedBox.shrink()]);
          },
        ),
        ValueListenableBuilder<String?>(
          valueListenable: sync.recoveryError,
          builder: (context, error, _) {
            if (error == null) return const SizedBox.shrink();
            return MaterialBanner(
              content: SelectableText(error),
              actions: [
                ValueListenableBuilder<bool>(
                  valueListenable: sync.writerStateRecoveryRequired,
                  builder: (context, recoveryRequired, _) {
                    if (!recoveryRequired) return const SizedBox.shrink();
                    return TextButton(
                      onPressed: () async {
                        try {
                          await sync.recoverLostWriterState();
                        } on Object catch (failure) {
                          sync.lastFailures.value = ['recovery failed: $failure'];
                        }
                      },
                      child: const Text('Start a new device identity'),
                    );
                  },
                ),
                TextButton(
                  onPressed: () async {
                    await Clipboard.setData(ClipboardData(text: error));
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Error copied to clipboard')));
                  },
                  child: const Text('Copy error'),
                ),
              ],
            );
          },
        ),
        ValueListenableBuilder<List<String>>(
          valueListenable: sync.lastFailures,
          builder: (context, failures, _) {
            if (failures.isEmpty) return const SizedBox.shrink();
            return MaterialBanner(
              content: Text('Sync problems (local data is preserved):\n${failures.take(3).join('\n')}'),
              actions: [TextButton(onPressed: () => sync.lastFailures.value = const [], child: const Text('Dismiss'))],
            );
          },
        ),
      ],
    );
  }
}

/// Conflict surface for the active page: concurrent content/structure saves
/// are preserved until an explicit user resolution transaction (§5.1, §7) —
/// there is no automatic text merge. Content conflicts offer each competing
/// version verbatim; structural and identity conflicts point at the explicit
/// resolution API.
class ConflictBanner extends StatelessWidget {
  const ConflictBanner({required this.pageId, super.key});

  final String pageId;

  @override
  Widget build(BuildContext context) {
    final sync = di<VaultRuntimeAdapter>();
    return Column(
      children: [
        ValueListenableBuilder<List<FieldConflict>>(
          valueListenable: sync.fieldConflicts,
          builder: (context, conflicts, _) {
            final mine = conflicts.where((conflict) => _onPage(sync, conflict.blockId)).toList();
            if (mine.isEmpty) return const SizedBox.shrink();
            final conflict = mine.first;
            return MaterialBanner(
              content: Text('Content conflict on ${conflict.field}: ${mine.length} competing version(s) need an explicit decision.'),
              actions: [
                for (final version in conflict.versions.take(2))
                  TextButton(
                    onPressed: () async {
                      try {
                        await sync.resolveFieldConflict(conflict, version.value);
                      } on Object catch (failure) {
                        sync.lastFailures.value = ['resolution failed: $failure'];
                      }
                    },
                    child: Text(_preview(version.value)),
                  ),
              ],
            );
          },
        ),
        ValueListenableBuilder<List<StructuralConflict>>(
          valueListenable: sync.structuralConflicts,
          builder: (context, conflicts, _) {
            final mine = conflicts.where((conflict) => _onPage(sync, conflict.blockId)).toList();
            if (mine.isEmpty) return const SizedBox.shrink();
            final conflict = mine.first;
            final state = sync.mergeState;
            // "Keep current" is offered only when the displayed placement is
            // unambiguous (§7 fallbacks resolve to it deterministically);
            // otherwise picking a side silently would be unsafe.
            final placement = state.displayedPlacement(conflict.blockId);
            final acceptsDelete = switch (conflict.kind) {
              StructuralConflictKind.deleteModify || StructuralConflictKind.deleteMove || StructuralConflictKind.newChildInDeletedSubtree => true,
              _ => false,
            };
            return MaterialBanner(
              content: Text('Structure conflict (${conflict.kind.name}) on ${conflict.blockId}: ${mine.length} unresolved conflict(s) need an explicit decision.'),
              actions: [
                if (acceptsDelete)
                  TextButton(
                    onPressed: () async {
                      try {
                        await sync.resolveStructuralConflict(conflict, acceptDelete: true);
                      } on Object catch (failure) {
                        sync.lastFailures.value = ['resolution failed: $failure'];
                      }
                    },
                    child: const Text('Accept delete'),
                  ),
                if (placement != null)
                  TextButton(
                    onPressed: () async {
                      try {
                        await sync.resolveStructuralConflict(conflict, parentId: state.displayedParent(conflict.blockId), orderKey: placement.order);
                      } on Object catch (failure) {
                        sync.lastFailures.value = ['resolution failed: $failure'];
                      }
                    },
                    child: const Text('Keep current'),
                  ),
              ],
            );
          },
        ),
        ValueListenableBuilder<List<IdentityConflict>>(
          valueListenable: sync.identityConflicts,
          builder: (context, conflicts, _) {
            if (conflicts.isEmpty) return const SizedBox.shrink();
            return const MaterialBanner(
              content: Text('A block identity conflict was detected: the conflicting ID is isolated and needs explicit recovery.'),
              actions: [SizedBox.shrink()],
            );
          },
        ),
      ],
    );
  }

  bool _onPage(VaultRuntimeAdapter sync, String blockId) {
    // The page root id equals the page id only for root-level conflicts;
    // deeper blocks are matched by owning page through merge-state.
    final state = sync.mergeState;
    var current = blockId;
    final guard = <String>{};
    while (guard.add(current)) {
      final parent = state.displayedParent(current);
      if (parent == null) return current == pageId;
      current = parent;
    }
    return false;
  }

  String _preview(Object? value) {
    if (value is List) {
      final text = value.whereType<Map>().map((inline) => inline['text']).whereType<String>().join();
      return text.length > 24 ? '${text.substring(0, 24)}…' : text;
    }
    final raw = '$value';
    return raw.length > 24 ? '${raw.substring(0, 24)}…' : raw;
  }
}

/// Recovery-error surface for a blocked durable branch (a corrupted branch
/// WAL record): a banner with the explanation and the explicit "keep the
/// current page and stop protecting" action. Ordinary save errors do not set
/// `recoveryBlocked` and therefore do not show this banner or its button.
class WalRecoveryBanner extends StatelessWidget {
  const WalRecoveryBanner({required this.pageId, super.key});

  final String pageId;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<PageSaveInfo>(
      valueListenable: di<PersistenceSystem>().saveStateOf(pageId),
      // ignore: unnecessary_underscores
      builder: (_, info, __) {
        if (info.state != PageSaveState.error || !info.recoveryBlocked) {
          return const SizedBox.shrink();
        }
        return MaterialBanner(
          content: Text(info.lastError ?? 'Pending edits could not be recovered from the durable WAL.'),
          actions: [TextButton(onPressed: () => di<PersistenceSystem>().unblockBranchRecovery(pageId), child: const Text('Keep current page'))],
        );
      },
    );
  }
}

class _TabCloseButton extends StatefulWidget {
  const _TabCloseButton({required this.pageId, required this.isDirty});

  final String pageId;
  final bool isDirty;

  @override
  State<_TabCloseButton> createState() => _TabCloseButtonState();
}

class _TabCloseButtonState extends State<_TabCloseButton> {
  bool _isHovered = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final showClose = !widget.isDirty || _isHovered;

    return MouseRegion(
      onEnter: (_) => setState(() => _isHovered = true),
      onExit: (_) => setState(() => _isHovered = false),
      child: InkWell(
        onTap: () => di<PageSystem>().closePage(widget.pageId),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: showClose ? Icon(Icons.close, size: 14, color: theme.colorScheme.onSurfaceVariant) : Icon(Icons.circle, size: 8, color: theme.colorScheme.onSurfaceVariant),
        ),
      ),
    );
  }
}
