// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// HLC clock-integrity drift warning (docs/contracts/sync-security-v3.md
// §9.1, STORAGE_REDESIGN_PLAN.md §7): a transaction whose HLC physical time
// exceeds the reader's wall clock plus a threshold is reported as a drift
// warning. The record and its affected content remain visible and are
// applied under the ordinary merge rules; a warning MUST NOT exclude a
// stream suffix, leave causal descendants pending, or change merge-state.
// The local device's own stream is exempt.

import 'package:flutter/foundation.dart';

import 'package:noetec/entity/hlc.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';

/// Default warning threshold (§9.1): 60 000 ms. Vault-scoped local state —
/// it is configuration, not synced data.
const int defaultHlcDriftWarningThresholdMs = 60000;

/// One reported excessive-future observation.
final class HlcDriftWarning {
  const HlcDriftWarning({required this.streamId, required this.transactionId, required this.hlcPhysicalMs, required this.localTimeMs, required this.thresholdMs});

  final StreamId streamId;
  final TransactionId transactionId;
  final int hlcPhysicalMs;
  final int localTimeMs;
  final int thresholdMs;

  int get excessMs => hlcPhysicalMs - localTimeMs - thresholdMs;

  @override
  String toString() => 'HLC drift: ${transactionId.canonical} is ${excessMs}ms beyond the ${thresholdMs}ms threshold (hlc=$hlcPhysicalMs, local=$localTimeMs)';
}

/// Pure drift evaluation: exempts the own stream and never mutates any
/// merge or head state. [localTimeMs] is injected so tests and callers
/// control the clock; production code passes
/// `DateTime.now().millisecondsSinceEpoch`.
class HlcDriftMonitor {
  HlcDriftMonitor({required this.ownStreamId, this.warningThresholdMs = defaultHlcDriftWarningThresholdMs});

  /// The local device's stream: never drift-warned against itself (§9.1).
  final StreamId ownStreamId;

  /// Vault-scoped local threshold; MUST NOT be synced (§9.1).
  final int warningThresholdMs;

  /// Returns the warning for [transaction], or null when the transaction is
  /// within the threshold, belongs to the own stream, or carries an HLC key
  /// that fails strict parsing (the transaction codec rejects those before
  /// merge anyway).
  HlcDriftWarning? evaluate(SyncTransaction transaction, int localTimeMs) =>
      evaluateKey(streamId: transaction.streamId, transactionId: transaction.txId, hlcKey: transaction.hlcKey, localTimeMs: localTimeMs);

  /// Key-based form of [evaluate] for callers that hold only the compact
  /// applied-transaction metadata (merge-state summaries), not the full
  /// transaction.
  HlcDriftWarning? evaluateKey({required StreamId streamId, required TransactionId transactionId, required String hlcKey, required int localTimeMs}) {
    if (streamId == ownStreamId) return null;
    final Hlc hlc;
    try {
      hlc = Hlc.fromKey(hlcKey);
    } on FormatException {
      return null;
    }
    if (hlc.physicalMs <= localTimeMs + warningThresholdMs) return null;
    return HlcDriftWarning(streamId: streamId, transactionId: transactionId, hlcPhysicalMs: hlc.physicalMs, localTimeMs: localTimeMs, thresholdMs: warningThresholdMs);
  }
}

/// ChangeNotifier wrapper around [HlcDriftMonitor] exposing the warning
/// stream for UI/reporting. Warnings are observations only: the service
/// holds no merge, head, or sequence state and dropping its notifications
/// changes nothing about applied history.
class HlcDriftService extends ChangeNotifier {
  HlcDriftService({required StreamId ownStreamId, int warningThresholdMs = defaultHlcDriftWarningThresholdMs})
    : _monitor = HlcDriftMonitor(ownStreamId: ownStreamId, warningThresholdMs: warningThresholdMs);

  HlcDriftMonitor _monitor;

  final List<HlcDriftWarning> _warnings = [];

  HlcDriftMonitor get monitor => _monitor;

  /// Vault-scoped local configuration; changing it never rewrites history.
  int get warningThresholdMs => _monitor.warningThresholdMs;

  set warningThresholdMs(int value) {
    if (value < 0) {
      throw ArgumentError.value(value, 'warningThresholdMs', 'must not be negative');
    }
    _monitor = HlcDriftMonitor(ownStreamId: _monitor.ownStreamId, warningThresholdMs: value);
  }

  List<HlcDriftWarning> get warnings => List.unmodifiable(_warnings);

  /// Evaluates [transaction] against the wall clock. A returned warning is
  /// also recorded and notified; the caller applies the transaction under
  /// the ordinary merge rules regardless of the outcome.
  HlcDriftWarning? observe(SyncTransaction transaction) {
    final warning = _monitor.evaluate(transaction, DateTime.now().millisecondsSinceEpoch);
    if (warning != null) {
      _warnings.add(warning);
      notifyListeners();
    }
    return warning;
  }
}
