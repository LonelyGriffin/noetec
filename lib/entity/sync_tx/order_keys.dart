// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Fractional order keys for structural ordering
// (docs/contracts/sync-transactions-v3.md §7, STORAGE_REDESIGN_PLAN.md §7).
// Keys are non-empty strings over a restricted lowercase-letter schema,
// compared by their canonical UTF-8 byte order and then by transaction ID;
// IEEE floats are never used. Rebalancing happens only through explicit
// transactions, never as a reader-local normalization.

import 'dart:convert';

import 'package:noetec/entity/sync_tx/sync_identities.dart';

/// Thrown when an order key violates the restricted schema (§7).
class OrderKeyException extends FormatException {
  OrderKeyException(super.message, [super.source, super.offset]);
}

/// String fractional order keys over the alphabet `a`–`z`.
abstract final class FractionalOrderKeys {
  /// The alphabet: lowercase ASCII letters, in byte order.
  static const String alphabet = 'abcdefghijklmnopqrstuvwxyz';

  /// The middle letter, used as the initial key and the default extension.
  static const String _middle = 'n';

  /// Validates a key against the restricted schema: non-empty, ASCII
  /// lowercase letters only (§7).
  static void validate(String key) {
    if (key.isEmpty) {
      throw OrderKeyException('order key must not be empty');
    }
    for (final unit in key.codeUnits) {
      if (unit < 0x61 || unit > 0x7A) {
        throw OrderKeyException('order key must contain only lowercase ASCII letters: $key');
      }
    }
  }

  /// The canonical byte order of §7: UTF-8 bytes compared lexicographically.
  static int compare(String a, String b) {
    validate(a);
    validate(b);
    final left = utf8.encode(a);
    final right = utf8.encode(b);
    final length = left.length < right.length ? left.length : right.length;
    for (var i = 0; i < length; i++) {
      final comparison = left[i].compareTo(right[i]);
      if (comparison != 0) return comparison;
    }
    return left.length.compareTo(right.length);
  }

  /// The initial key for the first sibling.
  static String first() => _middle;

  /// A key strictly between [before] and [after]; a `null` bound is open.
  /// [before] MUST sort strictly before [after] when both are given.
  ///
  /// The key space has a floor: `a` is the minimum key, so no key can be
  /// generated below an `a`-leading bound ([between] with an open lower bound
  /// whose upper side starts at `a` throws [OrderKeyException]). Initial keys
  /// are `n`, and halving keeps generation away from the floor in practice.
  static String between(String? before, String? after) {
    if (before != null) validate(before);
    if (after != null) validate(after);
    if (before != null && after != null && compare(before, after) >= 0) {
      throw OrderKeyException('between requires before < after (got $before, $after)');
    }
    final buffer = StringBuffer();
    var index = 0;
    while (true) {
      final beforeChar = index < (before?.length ?? 0) ? before![index] : null;
      final afterChar = index < (after?.length ?? 0) ? after![index] : null;
      if (beforeChar == afterChar) {
        if (beforeChar == null) {
          // Both bounds are open at this position: the middle of the alphabet.
          buffer.write(_middle);
          return buffer.toString();
        }
        buffer.write(beforeChar);
        index++;
        continue;
      }
      // An open lower bound ranks one below `a`; an open upper bound ranks one
      // above `z`.
      final beforeRank = beforeChar == null ? -1 : alphabet.indexOf(beforeChar);
      final afterRank = afterChar == null ? alphabet.length : alphabet.indexOf(afterChar);
      if (afterRank - beforeRank > 1) {
        buffer.write(alphabet[beforeRank + (afterRank - beforeRank) ~/ 2]);
        return buffer.toString();
      }
      // No free letter at this position: consume the lower char and extend.
      if (beforeChar == null) {
        throw OrderKeyException('no order key below the a-floor: $after');
      }
      buffer.write(beforeChar);
      index++;
    }
  }

  /// A key strictly before [key].
  static String before(String key) => between(null, key);

  /// A key strictly after [key].
  static String after(String key) => between(key, null);

  /// Deterministic sibling ordering of §7: canonical byte order of the keys,
  /// ties broken by the placement version's transaction ID (never by arrival
  /// order or device identity). Equal keys on different blocks are not a
  /// conflict (§7).
  static int comparePlacements(String orderKeyA, ValueVersionId versionA, String orderKeyB, ValueVersionId versionB) {
    final byKey = compare(orderKeyA, orderKeyB);
    if (byKey != 0) return byKey;
    return versionA.transactionId.compareTo(versionB.transactionId);
  }
}
