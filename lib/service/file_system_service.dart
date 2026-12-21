// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:path/path.dart' as p;

import 'file_system_port.dart';

export 'file_system_port.dart';

class FileSystemServiceImpl implements IFileSystemService {
  @override
  Future<bool> directoryExists(String path) => Directory(path).exists();

  @override
  Future<void> createDirectory(String path) => Directory(path).create(recursive: true);

  @override
  Future<String> readFile(String path) => File(path).readAsString();

  @override
  Future<void> writeFile(String path, String content) => File(path).writeAsString(content);

  @override
  Future<bool> fileExists(String path) => File(path).exists();

  @override
  Future<String?> pickDirectory() => FilePicker.getDirectoryPath();

  @override
  Future<List<FileEntry>> listDirectory(String path) async {
    final dir = Directory(path);
    try {
      final result = <FileEntry>[];
      await for (final entry in dir.list()) {
        try {
          if (entry is Directory) {
            result.add(FileEntry(name: p.basename(entry.path), path: entry.path, isDirectory: true));
          } else if (entry is File) {
            result.add(FileEntry(name: p.basename(entry.path), path: entry.path, isDirectory: false, lastModified: await entry.lastModified()));
          }
        } on FileSystemException {
          if (await entry.exists()) rethrow;
        }
      }
      return result;
    } on FileSystemException {
      if (!await dir.exists()) return const [];
      rethrow;
    }
  }

  @override
  Future<void> deleteFile(String path) => File(path).delete();

  @override
  Future<void> deleteDirectory(String path) => Directory(path).delete(recursive: true);

  @override
  Future<void> renameFileOrDirectory(String oldPath, String newPath) async {
    final oldFile = File(oldPath);
    if (await oldFile.exists()) {
      await oldFile.rename(newPath);
      return;
    }
    final oldDir = Directory(oldPath);
    if (await oldDir.exists()) {
      await oldDir.rename(newPath);
      return;
    }
    throw FileSystemException('Cannot rename a non-existent file or directory', oldPath);
  }
}
