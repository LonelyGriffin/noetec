// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:io';

class VaultFolderFixture {
  final String rootPath;
  final Directory _tempDir;

  VaultFolderFixture._({required this.rootPath, required Directory tempDir}) : _tempDir = tempDir;

  static Future<VaultFolderFixture> createEmpty() async {
    final temp = Directory.systemTemp.createTempSync('noetec_e2e_parent_');
    return VaultFolderFixture._(rootPath: temp.path, tempDir: temp);
  }

  Future<void> dispose() => _tempDir.delete(recursive: true);
}
