// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:io';

import 'package:noetec/entity/page/schema/materialized_page.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/systems/storage_engine/page_materializer.dart';
import 'package:noetec/systems/stream_v3_system/segment_codec.dart';
import 'package:noetec/systems/sync_v3_system/merge_state.dart';
import 'package:noetec/systems/sync_v3_system/sync_authorization.dart';
import 'package:noetec/systems/sync_v3_system/sync_discovery.dart';
import 'package:noetec/systems/sync_v3_system/sync_rebuild.dart';
import 'package:path/path.dart' as p;

final class VaultTrustAnchor {
  const VaultTrustAnchor({required this.ownerUserId, required this.ownerPublicKey});

  final String ownerUserId;
  final String ownerPublicKey;
}

final class VaultReadSnapshot {
  VaultReadSnapshot({required this.state, required List<MaterializedPage> pages, required this.appliedTransactions, required List<String> issues})
    : pages = List.unmodifiable(pages),
      issues = List.unmodifiable(issues);

  final MergeState state;
  final List<MaterializedPage> pages;
  final int appliedTransactions;
  final List<String> issues;

  bool get isComplete => issues.isEmpty;
}

final class VaultReaderException implements Exception {
  VaultReaderException(this.message);

  final String message;

  @override
  String toString() => 'VaultReaderException: $message';
}

/// Independently verifies and materializes a vault without opening local writer
/// state, creating files, or starting application services.
final class VaultReader {
  VaultReader._({required this.vaultRoot, required this.trust, required ICryptoService crypto}) : _crypto = crypto;

  final String vaultRoot;
  final VaultTrustAnchor trust;
  final ICryptoService _crypto;

  VaultReadSnapshot? _snapshot;
  bool _closed = false;

  static Future<VaultReader> open({required String vaultRoot, required VaultTrustAnchor trust, ICryptoService? crypto}) async {
    if (trust.ownerUserId.isEmpty || trust.ownerPublicKey.isEmpty) {
      throw ArgumentError('the vault trust anchor must identify the owner and public key');
    }
    return VaultReader._(vaultRoot: vaultRoot, trust: trust, crypto: crypto ?? CryptoServiceImpl());
  }

  Future<VaultReadSnapshot> readSnapshot() async {
    _requireOpen();
    return _snapshot ??= await _load();
  }

  Future<VaultReadSnapshot> verify() async {
    _requireOpen();
    return _snapshot = await _load();
  }

  Future<List<MaterializedPage>> listPages() async => (await readSnapshot()).pages;

  Future<MaterializedPage?> readPage(String pageId) async {
    for (final page in (await readSnapshot()).pages) {
      if (page.pageId == pageId) return page;
    }
    return null;
  }

  void close() {
    _snapshot = null;
    _closed = true;
  }

  Future<VaultReadSnapshot> _load() async {
    final syncRoot = p.join(vaultRoot, '.sync');
    final registries = await _loadRegistries(syncRoot);
    final issues = <String>[];
    final segments = await _loadSegments(syncRoot, registries, issues);
    final rebuild = SyncStateRebuilder().materialize(segments);
    issues.addAll(rebuild.rejections);
    if (rebuild.pending.isNotEmpty) {
      issues.add('${rebuild.pending.length} transaction(s) are pending missing causal history');
    }
    issues.addAll(rebuild.coverageGaps.map((gap) => gap.toString()));
    final materializer = PageMaterializer();
    final pages = [for (final root in materializer.pageRootIds(rebuild.state)) materializer.materializePage(rebuild.state, root)!];
    return VaultReadSnapshot(state: rebuild.state, pages: pages, appliedTransactions: rebuild.applied, issues: issues);
  }

  Future<VerifiedRegistries> _loadRegistries(String syncRoot) async {
    final usersFile = File(p.join(syncRoot, 'users.json'));
    final usersJson = await usersFile.exists() ? await usersFile.readAsBytes() : null;
    final deviceJsons = <String, List<int>>{};
    final devicesDir = Directory(p.join(syncRoot, 'devices'));
    if (await devicesDir.exists()) {
      await for (final entity in devicesDir.list()) {
        if (entity is! File || !entity.path.endsWith('.json')) continue;
        final name = p.basename(entity.path);
        deviceJsons[name.substring(0, name.length - '.json'.length)] = await entity.readAsBytes();
      }
    }
    final result = await SyncRegistriesLoader(
      crypto: _crypto,
    ).verify(ownerUserId: trust.ownerUserId, trustedOwnerKey: trust.ownerPublicKey, usersJson: usersJson, deviceJsons: deviceJsons);
    if (!result.accepted || result.registries == null) {
      throw VaultReaderException(result.failures.map((failure) => failure.toString()).join('; '));
    }
    return result.registries!;
  }

  Future<Map<StreamId, List<VerifiedSegment>>> _loadSegments(String syncRoot, VerifiedRegistries registries, List<String> issues) async {
    final streamsDir = Directory(p.join(syncRoot, syncStreamsDirName));
    if (!await streamsDir.exists()) return const {};
    final streamNames = <String>[];
    await for (final entity in streamsDir.list()) {
      if (entity is Directory) streamNames.add(p.basename(entity.path));
    }
    final discovery = const SyncDiscovery().scan(
      listStreamDirs: () => streamNames,
      listSegmentFiles: (streamDir) {
        final directory = Directory(p.join(streamsDir.path, streamDir));
        return directory.listSync().whereType<File>().map((file) => p.basename(file.path)).toList();
      },
    );
    issues.addAll(discovery.rejections.map((rejection) => rejection.toString()));
    final result = <StreamId, List<VerifiedSegment>>{};
    for (final stream in discovery.streams) {
      final key = registries.keyForActiveStream(stream.streamId);
      if (key == null) {
        issues.add('${stream.streamId.canonical}: stream is not authorized by the verified registries');
        continue;
      }
      final files = [...stream.sealed, if (!stream.hasActiveConflict) ...stream.actives];
      final verified = <VerifiedSegment>[];
      for (final file in files) {
        final nativePath = p.join(streamsDir.path, stream.streamId.canonical, file.fileName);
        final read = await const SegmentCodec().readAndVerify(
          await File(nativePath).readAsBytes(),
          SegmentReadRequest(streamId: stream.streamId, segmentId: file.segmentId, publicKeyBase64Url: key, sealedFile: !file.isActive),
          _crypto,
        );
        switch (read) {
          case SegmentReadValid(:final segment):
            verified.add(segment);
          case SegmentReadInvalid(:final rejection):
            issues.add('${stream.streamId.canonical}/${file.fileName}: $rejection');
        }
      }
      if (verified.isNotEmpty) result[stream.streamId] = verified;
    }
    return result;
  }

  void _requireOpen() {
    if (_closed) throw StateError('vault reader is closed');
  }
}
