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
