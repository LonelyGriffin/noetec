// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:noetec/systems/sync_v3_system/sync_rebuild.dart';

abstract interface class StoragePageSource {
  List<RebuiltPage> listPages();
  RebuiltPage? readPage(String pageId);
}
