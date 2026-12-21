// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:command_it/command_it.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:noetec/systems/page_system/page_catalog_service.dart';
import 'package:noetec/systems/page_system/page_rename_controller.dart';
import 'package:noetec/systems/page_system/page_system.dart';
import 'package:watch_it/watch_it.dart';

class PagesPanel extends WatchingWidget {
  const PagesPanel({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final entries = watchValue<PageCatalogService, List<PageCatalogEntry>>((s) => s.entries);
    final catalogService = di<PageCatalogService>();
    registerHandler<PageRenameController, CommandError<String>?>(
      select: (controller) => controller.confirmCommand.errors,
      handler: (context, error, cancel) {
        if (error == null) return;
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not rename page: ${error.error}')));
      },
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
          child: Row(
            children: [
              Expanded(
                child: Text('Pages', style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600)),
              ),
              IconButton(icon: const Icon(Icons.add, size: 18), tooltip: 'New Page', onPressed: () => _createPage(catalogService)),
            ],
          ),
        ),
        Expanded(
          child: entries.isEmpty
              ? Center(
                  child: Text('No pages yet', style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
                )
              : ListView(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  children: [for (final entry in entries) _PageEntryTile(key: ValueKey('page-${entry.pageId}'), entry: entry)],
                ),
        ),
      ],
    );
  }

  Future<void> _createPage(PageCatalogService catalogService) async {
    final pageId = await catalogService.createPage();
    final page = await di<PageSystem>().loadPage(pageId);
    di<PageRenameController>().beginCommand.run(page.id);
  }
}

class _PageEntryTile extends StatefulWidget {
  const _PageEntryTile({required this.entry, super.key});

  final PageCatalogEntry entry;

  @override
  State<_PageEntryTile> createState() => _PageEntryTileState();
}

class _PageEntryTileState extends State<_PageEntryTile> {
  @override
  Widget build(BuildContext context) {
    final entry = widget.entry;
    final theme = Theme.of(context);
    final catalogService = di<PageCatalogService>();
    final renameController = di<PageRenameController>();

    return ListenableBuilder(
      listenable: Listenable.merge([renameController.activePageId, catalogService.selectedPageId]),
      builder: (context, _) {
        final isRenaming = renameController.activePageId.value == entry.pageId;
        final isSelected = catalogService.selectedPageId.value == entry.pageId;

        return InkWell(
          borderRadius: BorderRadius.circular(6),
          onTap: () => _handleTap(catalogService, renameController, entry),
          child: Container(
            decoration: BoxDecoration(color: isSelected ? theme.colorScheme.primaryContainer.withValues(alpha: 0.3) : null, borderRadius: BorderRadius.circular(6)),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            child: Row(
              children: [
                Icon(Icons.article_outlined, size: 18, color: theme.colorScheme.onSurfaceVariant),
                const SizedBox(width: 8),
                Expanded(
                  child: isRenaming
                      ? _RenameField(key: ValueKey('rename-${entry.pageId}'), entry: entry)
                      : Text(entry.name, style: theme.textTheme.bodyMedium, overflow: TextOverflow.ellipsis),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  void _handleTap(PageCatalogService catalogService, PageRenameController renameController, PageCatalogEntry entry) {
    final isSecondTap = catalogService.selectedPageId.value == entry.pageId;
    catalogService.selectedPageId.value = entry.pageId;

    if (isSecondTap) {
      renameController.beginCommand.run(entry.pageId);
    } else {
      _openPage(entry);
    }
  }

  Future<void> _openPage(PageCatalogEntry entry) async {
    try {
      await di<PageSystem>().loadPage(entry.pageId);
    } on Object catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not open page: $error')));
    }
  }
}

class _RenameField extends StatefulWidget {
  const _RenameField({required this.entry, super.key});

  final PageCatalogEntry entry;

  @override
  State<_RenameField> createState() => _RenameFieldState();
}

class _RenameFieldState extends State<_RenameField> {
  late final TextEditingController _controller;
  late final FocusNode _focusNode;
  late final PageRenameController _rename;
  bool _cancelled = false;

  @override
  void initState() {
    super.initState();
    _rename = di<PageRenameController>();
    _controller = TextEditingController(text: widget.entry.name);
    _focusNode = FocusNode(onKeyEvent: _onKeyEvent);
    _focusNode.addListener(_onFocusChange);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _focusNode.requestFocus();
      _controller.selection = TextSelection(baseOffset: 0, extentOffset: _controller.text.length);
    });
  }

  KeyEventResult _onKeyEvent(FocusNode node, KeyEvent event) {
    if (event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.escape) {
      _onCancel();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _onFocusChange() {
    if (!_focusNode.hasFocus && !_cancelled) {
      _onCommit();
    }
  }

  void _onCommit() {
    if (_cancelled) return;
    _rename.confirmCommand.run(_controller.text);
  }

  void _onCancel() {
    _cancelled = true;
    _rename.cancelCommand.run();
  }

  @override
  void dispose() {
    _focusNode.removeListener(_onFocusChange);
    _focusNode.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return TextField(
      controller: _controller,
      focusNode: _focusNode,
      autofocus: true,
      decoration: const InputDecoration(isDense: true, contentPadding: EdgeInsets.symmetric(vertical: 2, horizontal: 4), border: InputBorder.none),
      style: Theme.of(context).textTheme.bodyMedium,
      onSubmitted: (_) => _onCommit(),
    );
  }
}
