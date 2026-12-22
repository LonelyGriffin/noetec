// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:noetec/service/file_system_service.dart';

class TestFileSystemService extends FileSystemServiceImpl {
  String? nextPickPath;

  @override
  Future<String?> pickDirectory() async => nextPickPath;
}
