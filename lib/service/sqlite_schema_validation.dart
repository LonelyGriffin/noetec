// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:sqlite3/sqlite3.dart';

/// Declarative shape of one required SQLite table.
typedef SqliteTableShape = ({List<String> columns, String createSql});

/// Validates required tables, ordered columns, complete table definitions, and
/// explicit indexes against the same declarations used to create the schema.
///
/// Comparing the normalized `sqlite_master.sql` supplements `table_info` with
/// primary-key, uniqueness, CHECK, DEFAULT, and other constraints that pragma
/// does not fully describe. Formatting and `IF NOT EXISTS` do not affect the
/// comparison. Any mismatch is reported as a generic [FormatException]; the
/// caller decides whether the database is irreplaceable or rebuildable.
void validateSqliteSchema(Database db, {required Map<String, SqliteTableShape> tables, Map<String, String> indexes = const {}}) {
  for (final entry in tables.entries) {
    final name = entry.key;
    final shape = entry.value;
    final table = db.select("SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ?", [name]);
    if (table.length != 1) {
      throw FormatException('required table $name is missing or ambiguous');
    }
    final actualColumns = [for (final row in db.select('PRAGMA table_info($name);')) row['name'] as String];
    if (!_stringsEqual(actualColumns, shape.columns)) {
      throw FormatException('table $name columns $actualColumns do not match ${shape.columns}');
    }
    final actualSql = table.single['sql'] as String;
    if (_normalizeSql(actualSql) != _normalizeSql(shape.createSql)) {
      throw FormatException('table $name definition does not match the required constraints');
    }
  }

  for (final entry in indexes.entries) {
    final rows = db.select("SELECT sql FROM sqlite_master WHERE type = 'index' AND name = ?", [entry.key]);
    if (rows.length != 1 || _normalizeSql(rows.single['sql'] as String) != _normalizeSql(entry.value)) {
      throw FormatException('required index ${entry.key} is missing or has a different definition');
    }
  }
}

String _normalizeSql(String sql) =>
    sql.replaceAll(RegExp(r'\bIF\s+NOT\s+EXISTS\b', caseSensitive: false), '').replaceAll(RegExp(r'\s+'), ' ').replaceAll(RegExp(r'\s*([(),;])\s*'), r'$1').trim();

bool _stringsEqual(List<String> a, List<String> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
