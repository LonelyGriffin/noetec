// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:flutter/material.dart';
import 'package:get_it/get_it.dart';
import 'package:logging/logging.dart';
import 'package:noetec/app/router.dart';
import 'package:noetec/systems/page_system/page_system.dart';
import 'package:noetec/systems/persistence_system/persistence_system.dart';
import 'package:noetec/systems/vault/vault_system.dart';

Future<void> saveOnLifecyclePause({required Future<void> Function() saveAll, required Future<void> Function() saveSession, Logger? logger}) async {
  final log = logger ?? Logger('MainApp');
  await Future.wait(<Future<void>>[
    Future.sync(saveAll).catchError((Object error, StackTrace stackTrace) {
      log.warning('Failed to save pages on lifecycle pause', error, stackTrace);
    }),
    Future.sync(saveSession).catchError((Object error, StackTrace stackTrace) {
      log.warning('Failed to save session on lifecycle pause', error, stackTrace);
    }),
  ]);
}

class MainApp extends StatefulWidget {
  const MainApp({super.key});

  @override
  State<MainApp> createState() => _MainAppState();
}

class _MainAppState extends State<MainApp> with WidgetsBindingObserver {
  late final _router = createRouter(GetIt.I<VaultSystem>().currentVault);

  static const _appTitle = 'Noetec';
  static final _appTheme = ThemeData(colorScheme: ColorScheme.fromSeed(seedColor: Colors.indigo), useMaterial3: true);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _router.dispose();
    super.dispose();
  }

  @override
  Future<void> didChangeAppLifecycleState(AppLifecycleState state) async {
    if (state == AppLifecycleState.paused || state == AppLifecycleState.detached) {
      await saveOnLifecyclePause(saveAll: GetIt.I<PersistenceSystem>().saveAll, saveSession: GetIt.I<PageSystem>().saveSession);
    }
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp.router(title: _appTitle, theme: _appTheme, routerConfig: _router);
  }
}
