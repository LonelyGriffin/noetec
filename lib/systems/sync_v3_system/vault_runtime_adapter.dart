// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:noetec/entity/page/schema/blob_reference.dart';
import 'package:noetec/entity/page/schema/materialized_page.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/service/device_service.dart';
import 'package:noetec/service/id_service.dart';
import 'package:noetec/service/trust_store.dart';
import 'package:noetec/service/user_service.dart';
import 'package:noetec/systems/persistence_system/v3/branch_wal_record.dart';
import 'package:noetec/systems/persistence_system/v3/writer_state_store.dart';
import 'package:noetec/systems/registry_system/registry_service_port.dart';
import 'package:noetec/systems/storage_engine/materialized_page_source.dart';
import 'package:noetec/systems/storage_engine/observable_value.dart';
import 'package:noetec/systems/storage_engine/storage_ports.dart';
import 'package:noetec/systems/storage_engine/vault_writer.dart';
import 'package:noetec/systems/stream_v3_system/segment_owner_writer.dart';
import 'package:noetec/systems/sync_v3_system/blob_publication.dart';
import 'package:noetec/systems/sync_v3_system/merge_state.dart';
import 'package:noetec/systems/sync_v3_system/save_transaction_builder.dart';
import 'package:noetec/systems/sync_v3_system/sync_pipeline.dart';
import 'package:noetec/systems/sync_v3_system/sync_transport.dart';

export 'package:noetec/systems/storage_engine/vault_writer.dart'
    show VaultRuntimeStatus, VaultChangesEvent, SavePublication, SaveStageException, SegmentFileBytesLoader, WriterStateLostException, activeSegmentRotationBytes;

final class VaultRuntimeAdapter implements MaterializedPageSource {
  VaultRuntimeAdapter({
    required StorageVaultLifecycle vaultSystem,
    required StorageIndex indexSystem,
    required IRegistryService registry,
    required IUserService userService,
    required IDeviceService deviceService,
    required ITrustStore trustStore,
    required ICryptoService crypto,
    required IIdService idService,
    required StorageClock hlcService,
    SyncTransport Function(String syncRoot)? transportFactory,
    SegmentPublisher? segmentPublisher,
    SegmentFileBytesLoader? segmentFileBytesLoader,
    Duration syncDebounce = const Duration(milliseconds: 500),
    int activeSegmentRotationThreshold = activeSegmentRotationBytes,
    bool Function(String vaultId)? vaultCreatedOverride,
  }) : _writer = VaultWriter(
         vaultSystem: vaultSystem,
         indexSystem: indexSystem,
         registry: registry,
         userService: userService,
         deviceService: deviceService,
         trustStore: trustStore,
         crypto: crypto,
         idService: idService,
         hlcService: hlcService,
         transportFactory: transportFactory,
         segmentPublisher: segmentPublisher,
         segmentFileBytesLoader: segmentFileBytesLoader,
         syncDebounce: syncDebounce,
         activeSegmentRotationThreshold: activeSegmentRotationThreshold,
         vaultCreatedOverride: vaultCreatedOverride,
       ) {
    status = _mirror(_writer.status);
    recoveryError = _mirror(_writer.recoveryError);
    writerStateRecoveryRequired = _mirror(_writer.writerStateRecoveryRequired);
    recoveryPending = _mirror(_writer.recoveryPending);
    historyCoverageGap = _mirror(_writer.historyCoverageGap);
    lastFailures = _mirror(_writer.lastFailures);
    waitingBlobs = _mirror(_writer.waitingBlobs);
    fieldConflicts = _mirror(_writer.fieldConflicts);
    structuralConflicts = _mirror(_writer.structuralConflicts);
    identityConflicts = _mirror(_writer.identityConflicts);
    pagesVersion = _mirror(_writer.pagesVersion);
  }

  final VaultWriter _writer;
  final List<({ObservableValue<dynamic> source, void Function() listener})> _mirrors = [];

  VaultWriter get engine => _writer;

  late final ValueNotifier<VaultRuntimeStatus> status;
  late final ValueNotifier<String?> recoveryError;
  late final ValueNotifier<bool> writerStateRecoveryRequired;
  late final ValueNotifier<bool> recoveryPending;
  late final ValueNotifier<List<String>> historyCoverageGap;
  late final ValueNotifier<List<String>> lastFailures;
  late final ValueNotifier<List<BlobReference>> waitingBlobs;
  late final ValueNotifier<List<FieldConflict>> fieldConflicts;
  late final ValueNotifier<List<StructuralConflict>> structuralConflicts;
  late final ValueNotifier<List<IdentityConflict>> identityConflicts;
  late final ValueNotifier<int> pagesVersion;

  Future<void> get ready => _writer.ready;
  Stream<VaultChangesEvent> get changes => _writer.changes;
  Duration get syncDebounce => _writer.syncDebounce;
  StreamId? get ownStreamId => _writer.ownStreamId;
  WriterStateStore? get writerState => _writer.writerState;
  MergeState get mergeState => _writer.mergeState;
  Map<String, BranchWalRecord> get restoredBranches => _writer.restoredBranches;
  List<BranchLoadFailure> get restoredBranchFailures => _writer.restoredBranchFailures;
  bool get isSyncRoundRunning => _writer.isSyncRoundRunning;

  bool Function(String vaultId)? get vaultCreatedOverride => _writer.vaultCreatedOverride;
  set vaultCreatedOverride(bool Function(String vaultId)? value) => _writer.vaultCreatedOverride = value;

  void init() => _writer.init();

  BlockSaveBase captureBase(String blockId) => _writer.captureBase(blockId);
  @override
  List<MaterializedPage> listPages() => _writer.listPages();
  @override
  MaterializedPage? readPage(String pageId) => _writer.readPage(pageId);

  Future<SavePublication> publishSave({
    required List<TxChange> changes,
    required List<String> affectedBlockIds,
    List<RequiredBlob> requiredBlobs = const [],
    TransactionId? txId,
  }) => _writer.publishSave(changes: changes, affectedBlockIds: affectedBlockIds, requiredBlobs: requiredBlobs, txId: txId);

  Future<({String pageId})> createPage({String? title}) => _writer.createPage(title: title);
  Future<String> renamePage(String pageId, String newTitle) => _writer.renamePage(pageId, newTitle);
  Future<SavePublication> resolveFieldConflict(FieldConflict conflict, Object? value) => _writer.resolveFieldConflict(conflict, value);
  Future<SavePublication> resolveStructuralConflict(StructuralConflict conflict, {String? parentId, String? orderKey, bool acceptDelete = false}) =>
      _writer.resolveStructuralConflict(conflict, parentId: parentId, orderKey: orderKey, acceptDelete: acceptDelete);
  Future<SyncRoundResult?> runSyncRound() => _writer.runSyncRound();
  Future<void> recoverLostWriterState() => _writer.recoverLostWriterState();

  ValueNotifier<T> _mirror<T>(ObservableValue<T> source) {
    final target = _MirroredNotifier<T>(source);
    void listener() => target.syncFromSource();
    source.addListener(listener);
    _mirrors.add((source: source, listener: listener));
    return target;
  }

  Future<void> dispose() async {
    for (final mirror in _mirrors) {
      mirror.source.removeListener(mirror.listener);
    }
    _mirrors.clear();
    await _writer.dispose();
    status.dispose();
    recoveryError.dispose();
    writerStateRecoveryRequired.dispose();
    recoveryPending.dispose();
    historyCoverageGap.dispose();
    lastFailures.dispose();
    waitingBlobs.dispose();
    fieldConflicts.dispose();
    structuralConflicts.dispose();
    identityConflicts.dispose();
    pagesVersion.dispose();
  }
}

final class _MirroredNotifier<T> extends ValueNotifier<T> {
  _MirroredNotifier(this.source) : super(source.value);

  final ObservableValue<T> source;

  void syncFromSource() => super.value = source.value;

  @override
  set value(T next) {
    source.value = next;
    super.value = next;
  }
}
