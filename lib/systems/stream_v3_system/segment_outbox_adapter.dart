// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

// Bridge between the durable publication outbox in writer state
// (`.noetec/state.sqlite`, persistence_system/v3) and the segment writer's
// recovery model (§9.1). `WriterStateStore.activeSegmentEntries()` returns
// the exact stored transaction bytes WITHOUT the LF terminator plus the
// affected set; this adapter decodes the transaction and appends the line
// terminator, producing [SegmentOutboxEntry] values from which
// `SegmentOwnerWriter.reconstruct` rebuilds the exact covered prefix after a
// torn write. This file is the only stream_v3_system dependency on the
// persistence layer; the persistence layer never depends back.

import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/entity/sync_tx/transaction_codec.dart';
import 'package:noetec/systems/persistence_system/v3/writer_state_store.dart';
import 'package:noetec/systems/stream_v3_system/segment_owner_writer.dart';

/// Converts one [ActiveSegmentEntry] into a [SegmentOutboxEntry].
///
/// [ActiveSegmentEntry.txBytes] are the exact stored transaction line bytes
/// without the LF terminator; the entry adds it back. The decoded
/// transaction must carry [ActiveSegmentEntry.seq] — the outbox is trusted
/// local state, but a mismatch means corrupted recovery data and must
/// surface loudly rather than produce a wrong seal.
SegmentOutboxEntry segmentOutboxEntryFromActive(ActiveSegmentEntry entry, {SyncTransactionCodec codec = const SyncTransactionCodec()}) {
  final txBytes = entry.txBytes;
  if (txBytes.isEmpty) {
    throw ArgumentError.value(txBytes, 'entry', 'outbox transaction bytes must not be empty');
  }
  if (txBytes.last == 0x0A) {
    throw ArgumentError.value(txBytes, 'entry', 'outbox transaction bytes must NOT include the LF terminator');
  }
  final SyncTransaction transaction;
  try {
    transaction = codec.decode(txBytes);
  } on TransactionFormatException catch (e) {
    throw ArgumentError.value(txBytes, 'entry', 'outbox transaction bytes do not decode: ${e.message}');
  }
  if (transaction.seq != entry.seq) {
    throw ArgumentError.value(entry.seq, 'entry', 'outbox seq ${entry.seq} does not match the decoded transaction seq ${transaction.seq}');
  }
  return SegmentOutboxEntry(transaction: transaction, lineBytes: [...txBytes, 0x0A]);
}

/// Converts a full outbox batch (seq-ascending, as returned by
/// `WriterStateStore.activeSegmentEntries()`) for [SegmentOwnerWriter.reconstruct].
List<SegmentOutboxEntry> segmentOutboxEntriesFromActive(List<ActiveSegmentEntry> entries, {SyncTransactionCodec codec = const SyncTransactionCodec()}) => [
  for (final entry in entries) segmentOutboxEntryFromActive(entry, codec: codec),
];
