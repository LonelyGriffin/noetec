// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'registry_models.dart';
import 'registry_reconciler.dart';

enum RegistryErrorReason { notActive, noLocalIdentity, canonicalInvalid, registryMissing, notOwner, cannotRevokeOwner, cannotRotateOwner, userRevoked }

final class RegistryError extends StateError {
  RegistryError(this.reason, [String? detail]) : super(detail ?? reason.name);

  final RegistryErrorReason reason;
}

final class RegistryReconcileReport {
  const RegistryReconcileReport({
    required this.mode,
    required this.merged,
    required this.newRevision,
    this.rejectedFiles = const [],
    this.droppedFiles = const [],
    this.removedFiles = const [],
    this.decisions = const [],
    this.note,
  });

  final String mode;
  final bool merged;
  final String? newRevision;
  final List<String> rejectedFiles;
  final List<String> droppedFiles;
  final List<String> removedFiles;
  final List<RecordMergeDecision> decisions;
  final String? note;
}

abstract interface class IRegistryService {
  Future<RegistryReconcileReport> reconcileUserRegistry();
  Future<RegistryReconcileReport> reconcileDeviceRegistry(String userId);
  Future<UserRegistry?> loadUserRegistry();
  Future<DeviceRegistry?> loadDeviceRegistry(String userId);
  Future<UserRegistry> addUser({required String userId, required String name, required String publicKey, List<String> permissions = const []});
  Future<UserRegistry> revokeUser(String userId);
  Future<UserRegistry> rotateUserKey({required String userId, required String newPublicKey});
  Future<DeviceRegistry> addDevice({required String deviceId, required String name});
  Future<DeviceRegistry> revokeDevice(String deviceId);
}
