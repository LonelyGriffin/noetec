// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:noetec/entity/page/schema/materialized_page.dart';

abstract interface class MaterializedPageSource {
  List<MaterializedPage> listPages();
  MaterializedPage? readPage(String pageId);
}
