// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html
//
// Re-export of the standalone in-memory [ISecureKeyStore] test fake so the
// integration tests share the same implementation (and production slot
// layout) as the unit-test harnesses — no per-tree copies that drift apart.

export '../../test/helpers/in_memory_secure_key_store.dart';
