// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Deep equality and hashing over JSON-shaped values (maps, lists, scalars).
// Shared by the page v4 domain schema and future sync payload types.

/// Structural equality over JSON-shaped values: maps compare by key set and
/// deep value equality regardless of member order, lists by ordered deep
/// equality, scalars by identity/equality.
bool jsonDeepEquals(Object? a, Object? b) {
  if (identical(a, b)) return true;
  if (a is Map && b is Map) {
    if (a.length != b.length) return false;
    for (final entry in a.entries) {
      if (!b.containsKey(entry.key) || !jsonDeepEquals(entry.value, b[entry.key])) return false;
    }
    return true;
  }
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!jsonDeepEquals(a[i], b[i])) return false;
    }
    return true;
  }
  return a == b;
}

/// Deep hash over JSON-shaped values, consistent with [jsonDeepEquals].
int jsonDeepHash(Object? value) {
  if (value is Map) {
    var hash = value.length;
    for (final entry in value.entries) {
      hash ^= Object.hash(entry.key, jsonDeepHash(entry.value));
    }
    return hash;
  }
  if (value is List) {
    var hash = value.length;
    for (final element in value) {
      hash = 0x1fffffff & (hash * 31 + jsonDeepHash(element));
    }
    return hash;
  }
  return value.hashCode;
}
