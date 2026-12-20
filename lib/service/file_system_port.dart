// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:async';

final class FileEntry {
  final String name;
  final String path;
  final bool isDirectory;
  final DateTime? lastModified;

  const FileEntry({required this.name, required this.path, required this.isDirectory, this.lastModified});
}

abstract interface class IFileSystemService {
  Future<bool> directoryExists(String path);
  Future<void> createDirectory(String path);
  Future<String> readFile(String path);
  Future<void> writeFile(String path, String content);
  Future<bool> fileExists(String path);
  Future<String?> pickDirectory();
  Future<List<FileEntry>> listDirectory(String path);
  Future<void> deleteFile(String path);
  Future<void> deleteDirectory(String path);
  Future<void> renameFileOrDirectory(String oldPath, String newPath);
  Stream<FileEntry> watchDirectory(String path, {Duration pollInterval = const Duration(seconds: 5)});
  Future<void> appendToFile(String path, String content);
}
