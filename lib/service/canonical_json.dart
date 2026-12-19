// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Canonical JSON codec for sync signing inputs. Delegates to the shared
// strict JSON primitives in strict_json.dart so that page v4 projections and
// sync payloads use one escaping profile, one key ordering, and one number
// model.

import 'package:noetec/service/strict_json.dart';

const canonicalJson = StrictCanonicalJsonCodec();

class StrictCanonicalJsonCodec {
  const StrictCanonicalJsonCodec();

  /// Deterministic canonical bytes: lexicographically sorted keys, the
  /// shared stable escaping profile, and safe integers only.
  List<int> encode(Object? value) => writeStrictJson(value);

  /// Strict parse: invalid UTF-8, duplicate object keys, floating-point
  /// values, and integers outside the interoperable range are rejected.
  Object? decode(List<int> bytes) => parseStrictJson(bytes);
}
