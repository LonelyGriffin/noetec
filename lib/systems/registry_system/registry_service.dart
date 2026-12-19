// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'dart:convert';

import 'package:logging/logging.dart';
import 'package:noetec/entity/hlc.dart';
import 'package:noetec/entity/user/user_identity.dart';
import 'package:noetec/service/crypto_service.dart';
import 'package:noetec/service/file_system_service.dart';
import 'package:noetec/service/hlc_service.dart';
import 'package:noetec/service/trust_store.dart';
import 'package:noetec/service/user_service.dart';
import 'package:noetec/systems/vault/vault_system.dart';
import 'package:path/path.dart' as p;

import 'registry_models.dart';
import 'registry_reconciler.dart';
import 'registry_record.dart';
import 'registry_signing.dart';

/// Stable error contract for the UI; detail messages remain internal.
enum RegistryErrorReason {
  /// No vault is open (the service is not active).
  notActive,

  /// The device has no local identity; every mutation is signed, so there is
  /// no mutation without an identity.
  noLocalIdentity,

  /// The canonical registry file exists but is malformed or fails
  /// verification — it is never overwritten (§9, non-destructive).
  canonicalInvalid,

  /// The canonical registry file is absent; nothing to mutate.
  registryMissing,

  /// The operation is owner-only and the local user is not the owner.
  notOwner,

  /// The owner record is the vault trust root and cannot be revoked (§2, §5).
  cannotRevokeOwner,

  /// The owner key is not rotated by an ordinary user-registry update (§5).
  cannotRotateOwner,

  /// The rotation target is a revocation tombstone; rotation must not
  /// resurrect a revoked identity (§7.1).
  userRevoked,
}

/// A [StateError] for compatibility; the UI maps [reason] to a safe message.
final class RegistryError extends StateError {
  RegistryError(this.reason, [String? detail]) : super(detail ?? reason.name);

  final RegistryErrorReason reason;
}

/// The outcome of reconciling one registry area (users, or one user's devices).
///
/// Every rejection and every dropped candidate is reported here (spec §7.1
/// "MUST report the dropped side rather than silently discarding it", §9).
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

  /// How the reconcile resolved:
  /// - `'noop'` — no valid candidate found;
  /// - `'fast-path'` — exactly one valid candidate; adopted;
  /// - `'three-way'` — per-record LWW merge from a common ancestor / cache;
  /// - `'lww-fallback'` — no common ancestor; file-level LWW (larger revision).
  final String mode;

  /// Whether the canonical file was (re)written.
  final bool merged;

  /// The new canonical file's `revision` HLC key, when [merged].
  final String? newRevision;

  /// Candidate files rejected (parse/structural error or failed signature) —
  /// treated as absent (§9).
  final List<String> rejectedFiles;

  /// Candidate files dropped by the file-level LWW fallback (reported, §7.1).
  final List<String> droppedFiles;

  /// Conflicted copies deleted after a successful commit.
  final List<String> removedFiles;

  /// The per-record decisions that explain each cross-side conflict.
  final List<RecordMergeDecision> decisions;

  /// A human-readable outcome note.
  final String? note;
}

/// Resolves keys from the local identity or last verified user registry.
/// The candidate file can never establish its own keys.
final class LocalRegistryKeyProvider implements IRegistryKeyProvider {
  LocalRegistryKeyProvider({required UserIdentity? localIdentity, required UserRegistry? lastVerifiedUserRegistry})
    : _local = localIdentity,
      _lastVerified = lastVerifiedUserRegistry;

  final UserIdentity? _local;
  final UserRegistry? _lastVerified;

  @override
  Future<String?> identityKeyFor(String userId) async {
    final local = _local;
    if (local != null && local.userId == userId) return local.publicKey;
    final registry = _lastVerified;
    if (registry != null) {
      for (final user in registry.users) {
        if (user.userId == userId) return user.publicKey;
      }
    }
    return null;
  }
}

/// Adds the invitation-pinned key only for [ownerUserId] when no verified
/// registry or local owner identity is available yet.
final class _TrustedOwnerKeyProvider implements IRegistryKeyProvider {
  _TrustedOwnerKeyProvider({required this.inner, required this.ownerUserId, required this.trustedOwnerKey});

  final IRegistryKeyProvider inner;
  final String ownerUserId;
  final String trustedOwnerKey;

  @override
  Future<String?> identityKeyFor(String userId) async => await inner.identityKeyFor(userId) ?? (userId == ownerUserId ? trustedOwnerKey : null);
}

/// Signed last-known-good wire map. Cached data is still verified before use.
final class KnownGoodEntry {
  const KnownGoodEntry({required this.wire, required this.revision});

  /// The full wire map (top-level `signature` included).
  final Map<String, dynamic> wire;

  /// The cached file's `revision` HLC key.
  final String revision;

  Map<String, dynamic> toJson() => {'revision': revision, 'wire': wire};

  factory KnownGoodEntry.fromJson(Map<String, dynamic> json) {
    final wire = json['wire'];
    if (wire is! Map || wire.keys.any((key) => key is! String)) {
      throw const FormatException('known-good entry is missing its "wire" map');
    }
    final revision = json['revision'];
    if (revision is! String) {
      throw const FormatException('known-good entry has a missing or invalid "revision" (expected a string)');
    }
    return KnownGoodEntry(revision: revision, wire: Map<String, dynamic>.from(wire));
  }
}

/// The last-known-good cache for both registry areas.
final class RegistryKnownGoodCache {
  RegistryKnownGoodCache(this._fileSystem, this._log) : _entries = {};

  final IFileSystemService _fileSystem;
  final Logger _log;
  final Map<String, KnownGoodEntry> _entries;

  static const _fileName = 'registry_known_good.json';

  static String path(String vaultRootPath) => p.join(vaultRootPath, '.noetec', _fileName);

  Future<void> load(String vaultRootPath) async {
    _entries.clear();
    final path = RegistryKnownGoodCache.path(vaultRootPath);
    if (!await _fileSystem.fileExists(path)) return;
    try {
      final content = await _fileSystem.readFile(path);
      final decoded = jsonDecode(content);
      if (decoded is! Map) {
        _log.warning('Known-good cache is corrupt, starting empty: top-level JSON is not an object');
        return;
      }
      final files = decoded['files'];
      if (files is! Map) return;
      for (final entry in files.entries) {
        final value = entry.value;
        if (value is! Map || value.keys.any((key) => key is! String)) {
          _log.warning('Known-good entry for ${entry.key} is corrupt, ignoring: not a JSON object');
          continue;
        }
        try {
          _entries[entry.key] = KnownGoodEntry.fromJson(value.cast<String, dynamic>());
        } on FormatException catch (e) {
          _log.warning('Known-good entry for ${entry.key} is corrupt, ignoring: $e');
        }
      }
    } on FormatException catch (e) {
      _log.warning('Known-good cache is corrupt, starting empty: $e');
    }
  }

  Future<void> save(String vaultRootPath) async {
    final data = {
      'files': {for (final e in _entries.entries) e.key: e.value.toJson()},
    };
    await _fileSystem.writeFile(RegistryKnownGoodCache.path(vaultRootPath), jsonEncode(data));
  }

  void put(String name, Map<String, dynamic> wire, String revision) => _entries[name] = KnownGoodEntry(wire: wire, revision: revision);

  KnownGoodEntry? get(String name) => _entries[name];

  void clear() => _entries.clear();
}

/// Verifies, reconciles and mutates user and device registries. Invalid
/// candidates are rejected; merged files are signed and replaced atomically.
abstract interface class IRegistryService {
  /// Reconciles the `users.json` candidates into a single canonical file.
  Future<RegistryReconcileReport> reconcileUserRegistry();

  /// Reconciles one user's `devices/<userId>.json` candidates.
  Future<RegistryReconcileReport> reconcileDeviceRegistry(String userId);

  /// The current (canonical) user registry, or `null` when absent/unreadable.
  Future<UserRegistry?> loadUserRegistry();

  /// The current (canonical) device registry for [userId], or `null`.
  Future<DeviceRegistry?> loadDeviceRegistry(String userId);

  /// Bootstraps `users.json` with the owner record (when absent — the local
  /// identity becomes the owner, §3.1), adds a new member, or re-adds a
  /// member after revoke; the owner signs every record and the file (§5).
  ///
  /// The owner record is never re-issued here: it is the vault trust root
  /// (§2, §5). [permissions] are the application-defined operation
  /// permissions of the (re-)issued record (§5: the vocabulary is
  /// application-defined; unknown permissions grant nothing); a re-issued
  /// record replaces the previous permissions.
  Future<UserRegistry> addUser({required String userId, required String name, required String publicKey, List<String> permissions = const []});

  /// Tombstones [userId] in `users.json` and re-signs the file (§5). The
  /// owner cannot be revoked this way (§2).
  Future<UserRegistry> revokeUser(String userId);

  /// Authorizes [newPublicKey] and preserves the previous key in history.
  /// Only the owner can rotate another user, never the owner trust root or a
  /// revoked user. Device registries are re-signed separately by their user.
  Future<UserRegistry> rotateUserKey({required String userId, required String newPublicKey});

  /// Adds a device allowlist record to the operator's `devices/<userId>.json`
  /// and re-signs the file (§7). A device record carries no key material
  /// (§2): it is a deviceId and metadata only.
  Future<DeviceRegistry> addDevice({required String deviceId, required String name});

  /// Revokes [deviceId] in the operator's `devices/<userId>.json` and
  /// re-signs the file (§7). The tombstone record stays in the file (§7.1).
  Future<DeviceRegistry> revokeDevice(String deviceId);
}

class RegistryServiceImpl implements IRegistryService {
  RegistryServiceImpl({
    required IFileSystemService fileSystem,
    required HlcService hlcService,
    required ICryptoService crypto,
    required IUserService userService,
    required VaultSystem vaultSystem,
    ITrustStore? trustStore,
    Logger? log,
  }) : _fileSystem = fileSystem,
       _hlcService = hlcService,
       _userService = userService,
       _vaultSystem = vaultSystem,
       _trustStore = trustStore,
       _log = log ?? Logger('RegistryService'),
       _reconciler = RegistryReconciler(),
       _signing = RegistrySigning(crypto) {
    _cache = RegistryKnownGoodCache(_fileSystem, _log);
    _vaultSystem.currentVault.addListener(_onVaultChanged);
  }

  final IFileSystemService _fileSystem;
  final HlcService _hlcService;
  final IUserService _userService;
  final VaultSystem _vaultSystem;
  final ITrustStore? _trustStore;
  final Logger _log;
  final RegistryReconciler _reconciler;
  final RegistrySigning _signing;
  late final RegistryKnownGoodCache _cache;

  String? _vaultRootPath;
  String? _vaultId;
  UserIdentity? _identity;
  UserRegistry? _lastVerifiedUserRegistry;
  String? _trustedOwnerKey;
  bool _cacheLoaded = false;

  bool get _isActive => _vaultRootPath != null;

  void _requireActive() {
    if (!_isActive) {
      throw RegistryError(RegistryErrorReason.notActive, 'RegistryService is not active (no vault open)');
    }
  }

  void _onVaultChanged() {
    final vault = _vaultSystem.currentVault.value;
    // The in-memory identity is scoped to the active vault; drop it together
    // with the registry's own cached state (fail closed on vault switches).
    _userService.clear();
    if (vault == null) {
      _vaultRootPath = null;
      _vaultId = null;
      _identity = null;
      _lastVerifiedUserRegistry = null;
      _trustedOwnerKey = null;
      _cacheLoaded = false;
      _cache.clear();
      return;
    }
    _vaultRootPath = vault.rootPath;
    _vaultId = vault.id;
    _identity = null;
    _lastVerifiedUserRegistry = null;
    _trustedOwnerKey = null;
    _cacheLoaded = false;
  }

  Future<void> _ensureCacheLoaded() async {
    if (_cacheLoaded) return;
    await _cache.load(_vaultRootPath!);
    _cacheLoaded = true;
  }

  // --- Paths ---------------------------------------------------------------

  String _syncDir(String root) => p.join(root, '.sync');

  String _devicesDir(String root) => p.join(_syncDir(root), 'devices');

  String _usersCanonicalPath(String root) => p.join(_syncDir(root), 'users.json');

  String _deviceCanonicalPath(String root, String userId) => p.join(_devicesDir(root), '$userId.json');

  bool _isUsersFile(String name) => name == 'users.json' || (name.startsWith('users (') && name.endsWith('.json'));

  String? _userIdFromDeviceFileName(String name) {
    if (!name.endsWith('.json')) return null;
    var stem = name.substring(0, name.length - 5); // strip ".json"
    final spaceIdx = stem.indexOf(' ');
    if (spaceIdx != -1) stem = stem.substring(0, spaceIdx);
    return stem.isEmpty ? null : stem;
  }

  String _nameOf(String path) => p.basename(path);

  /// §7.1 "Older state MUST NOT silently replace accepted newer
  /// authorization": when the known-good cache holds a newer revision than a
  /// lone candidate, the candidate is stale — it is rejected (reported,
  /// preserved on disk), never adopted through the fast path.
  String? _staleVersusKnownGood(String cacheKey, Hlc candidateRevision) {
    final known = _knownGoodRevision(cacheKey);
    if (known == null) return null;
    if (candidateRevision < known) {
      return 'stale: revision ${candidateRevision.toKey()} is older than the known-good revision ${known.toKey()}';
    }
    return null;
  }

  /// The cached known-good revision for [cacheKey], or null when absent or
  /// unparseable. The merge commit floors its new revision at this value
  /// (§7.1: a committed merge must never look older than the accepted
  /// newer authorization).
  Hlc? _knownGoodRevision(String cacheKey) {
    final entry = _cache.get(cacheKey);
    if (entry == null) return null;
    try {
      return Hlc.fromKey(entry.revision);
    } on FormatException {
      return null; // unparseable cache stamp: no comparison possible
    }
  }

  // --- Identity / key resolution ------------------------------------------

  /// Resolves the local identity, trusted owner key and last verified registry.
  /// Malformed identity or cache data grants no authorization.
  Future<({UserIdentity? identity, UserRegistry? lastVerified, String? trustedOwnerKey})> _resolveIdentity() async {
    final root = _vaultRootPath!;
    UserIdentity? identity;
    try {
      identity = await _userService.loadIdentity(root);
    } on Exception catch (e) {
      _log.warning('identity.json unreadable: $e');
    }
    UserRegistry? lastVerified;
    await _ensureCacheLoaded();
    final entry = _cache.get('users.json');
    if (entry != null) {
      try {
        lastVerified = UserRegistry.fromWireMap(entry.wire);
      } on Exception catch (e) {
        _log.warning('known-good users.json unreadable: $e');
      }
    }
    return (identity: identity, lastVerified: lastVerified, trustedOwnerKey: await _readTrustedOwnerKey(root));
  }

  /// The locally trusted owner key (sync-security-v2 §2), or `null` when the
  /// device has not established one (e.g. a fresh machine that has not yet
  /// created the vault or joined through a trusted invitation).
  Future<String?> _readTrustedOwnerKey(String root) async {
    final trustStore = _trustStore;
    if (trustStore == null) return null;
    try {
      return (await trustStore.pinnedKeys(root))[kVaultOwnerKeyId];
    } on Exception catch (e) {
      _log.warning('trusted owner key unreadable: $e');
      return null;
    }
  }

  Future<void> _refreshIdentity() async {
    final resolved = await _resolveIdentity();
    _identity = resolved.identity;
    _lastVerifiedUserRegistry = resolved.lastVerified;
    _trustedOwnerKey = resolved.trustedOwnerKey;
  }

  IRegistryKeyProvider _keyProvider({UserIdentity? identity, UserRegistry? lastVerified}) =>
      LocalRegistryKeyProvider(localIdentity: identity, lastVerifiedUserRegistry: lastVerified);

  // --- Reconcile -----------------------------------------------------------

  @override
  Future<RegistryReconcileReport> reconcileUserRegistry() async {
    _requireActive();
    final root = _vaultRootPath!;
    await _ensureCacheLoaded();
    await _refreshIdentity();

    final candidates = await _discoverUserFiles(root);
    final verified = await _verifyCandidates(candidates, _loadUserCandidate);
    final plan = _reconcileUsers(root, verified.valid, verified.rejected);
    final report = await _commitRegistry(
      _usersCanonicalPath(root),
      plan,
      revisionOf: (registry) => registry.revision,
      authorityIdOf: (registry) => registry.ownerUserId,
      unauthorizedNoteOf: (registry) => 'cannot re-sign merged users.json: local user is not the owner (${registry.ownerUserId})',
      signMerged: _signMergedUsers,
    );
    await _refreshUserCache(root);
    await _cache.save(root);
    _logReport('users.json', report);
    return report;
  }

  @override
  Future<RegistryReconcileReport> reconcileDeviceRegistry(String userId) async {
    _requireActive();
    final root = _vaultRootPath!;
    await _ensureCacheLoaded();
    await _refreshIdentity();

    final candidates = await _discoverDeviceFiles(root, userId);
    final verified = await _verifyCandidates(candidates, (path) => _loadDeviceCandidate(path, userId));
    final plan = _reconcileDevices(root, userId, verified.valid, verified.rejected);
    final report = await _commitRegistry(
      _deviceCanonicalPath(root, userId),
      plan,
      revisionOf: (registry) => registry.revision,
      authorityIdOf: (registry) => registry.userId,
      unauthorizedNoteOf: (registry) => 'cannot re-sign merged device registry: local user is not the owner (${registry.userId})',
      signMerged: _signMergedDevices,
    );
    await _refreshDeviceCache(root, userId);
    await _cache.save(root);
    _logReport('devices/$userId.json', report);
    return report;
  }

  // --- Discovery -----------------------------------------------------------

  Future<List<String>> _discoverUserFiles(String root) async {
    final syncDir = _syncDir(root);
    if (!await _fileSystem.directoryExists(syncDir)) return const [];
    final entries = await _fileSystem.listDirectory(syncDir);
    return [
      for (final e in entries)
        if (!e.isDirectory && _isUsersFile(e.name)) e.path,
    ];
  }

  Future<List<String>> _discoverDeviceFiles(String root, String userId) async {
    final devicesDir = _devicesDir(root);
    if (!await _fileSystem.directoryExists(devicesDir)) return const [];
    final entries = await _fileSystem.listDirectory(devicesDir);
    final files = <String>[];
    for (final e in entries) {
      if (e.isDirectory) continue;
      final owner = _userIdFromDeviceFileName(e.name);
      if (owner != userId) continue;
      files.add(e.path);
    }
    return files;
  }

  // --- Verification --------------------------------------------------------

  Future<({List<(String, R)> valid, List<String> rejected})> _verifyCandidates<R>(List<String> paths, Future<({R? registry, String? reason})> Function(String path) load) async {
    final valid = <(String, R)>[];
    final rejected = <String>[];
    for (final path in paths) {
      final result = await load(path);
      final registry = result.registry;
      if (registry == null) {
        rejected.add(path);
        _log.warning('rejected ${_nameOf(path)}: ${result.reason}');
      } else {
        valid.add((path, registry));
      }
    }
    return (valid: valid, rejected: rejected);
  }

  /// Parses, structurally validates, and fully verifies (whole-file and
  /// per-record signatures) one users.json candidate.
  ///
  /// Key resolution (§2, §5): the owner key resolves only from vault-scoped
  /// local state — the local identity (when the operator is the owner) or the
  /// last verified users.json (the known-good cache). The file's own records
  /// never vouch for a key: a self-attested owner record cannot verify.
  Future<({UserRegistry? registry, String? reason})> _loadUserCandidate(String path) async {
    UserRegistry reg;
    try {
      final content = await _fileSystem.readFile(path);
      final map = (jsonDecode(content) as Map).cast<String, dynamic>();
      reg = UserRegistry.fromWireMap(map);
      reg.validate();
    } on FormatException catch (e) {
      return (registry: null, reason: 'parse: $e');
    }
    final kp = _keyProvider(identity: _identity, lastVerified: _lastVerifiedUserRegistry);
    final trustedOwnerKey = _trustedOwnerKey;
    final effective = trustedOwnerKey == null ? kp : _TrustedOwnerKeyProvider(inner: kp, ownerUserId: reg.ownerUserId, trustedOwnerKey: trustedOwnerKey);
    final result = await _signing.verifyUserRegistry(reg, effective);
    if (!result.valid) {
      return (registry: null, reason: 'signature: ${result.issues.map((i) => i.toString()).join('; ')}');
    }
    return (registry: reg, reason: null);
  }

  Future<({DeviceRegistry? registry, String? reason})> _loadDeviceCandidate(String path, String userId) async {
    DeviceRegistry reg;
    try {
      final content = await _fileSystem.readFile(path);
      final map = (jsonDecode(content) as Map).cast<String, dynamic>();
      reg = DeviceRegistry.fromWireMap(map);
      reg.validate();
    } on FormatException catch (e) {
      return (registry: null, reason: 'parse: $e');
    }
    if (reg.userId != userId) {
      return (registry: null, reason: 'file name user $userId != content userId ${reg.userId}');
    }
    final kp = _keyProvider(identity: _identity, lastVerified: _lastVerifiedUserRegistry);
    final result = await _signing.verifyDeviceRegistry(reg, kp);
    if (!result.valid) {
      return (registry: null, reason: 'signature: ${result.issues.map((i) => i.toString()).join('; ')}');
    }
    return (registry: reg, reason: null);
  }

  // --- Reconcile: users ----------------------------------------------------

  _ReconcilePlan<UserRegistry> _reconcileUsers(String root, List<(String, UserRegistry)> valid, List<String> rejected) {
    final canonical = _usersCanonicalPath(root);
    if (valid.isEmpty) {
      return _ReconcilePlan<UserRegistry>(mode: 'noop', rejectedFiles: rejected, note: 'no valid users.json candidate');
    }
    if (valid.length == 1) {
      final (path, reg) = valid.single;
      final stale = _staleVersusKnownGood('users.json', reg.revision);
      if (stale != null) {
        _log.warning('rejected ${_nameOf(path)}: $stale');
        return _ReconcilePlan<UserRegistry>(mode: 'noop', rejectedFiles: [...rejected, path], note: stale);
      }
      return _ReconcilePlan<UserRegistry>(
        mode: 'adopt',
        reportMode: 'fast-path',
        registry: reg,
        sourcePath: path,
        toDelete: [
          for (final v in valid)
            if (v.$1 != canonical) v.$1,
        ],
        rejectedFiles: rejected,
      );
    }
    final owners = valid.map((v) => v.$2.ownerUserId).toSet();
    if (owners.length > 1) {
      // No common owner ⇒ no common ancestor ⇒ file-level LWW fallback.
      final sorted = [...valid]..sort((a, b) => a.$2.revision.compareTo(b.$2.revision));
      final winner = sorted.last;
      final losers = sorted.sublist(0, sorted.length - 1);
      final toDelete = [
        for (final l in losers)
          if (l.$1 != canonical) l.$1,
      ];
      return _ReconcilePlan<UserRegistry>(
        mode: 'adopt',
        reportMode: 'lww-fallback',
        registry: winner.$2,
        sourcePath: winner.$1,
        toDelete: toDelete,
        rejectedFiles: rejected,
        droppedFiles: [for (final l in losers) l.$1],
        note: 'file-level LWW: kept ${_nameOf(winner.$1)}, dropped ${[for (final l in losers) _nameOf(l.$1)].join(', ')}',
      );
    }
    return _perRecordMergeUsers(root, valid, rejected);
  }

  _ReconcilePlan<UserRegistry> _perRecordMergeUsers(String root, List<(String, UserRegistry)> valid, List<String> rejected) {
    final canonical = _usersCanonicalPath(root);
    final base = _mergeBase<UserRecord, UserRegistry>(valid, 'users.json', UserRegistry.fromWireMap, (file) => file.users, (file) => file.revision);
    final sides = <RegistryMergeSide<UserRecord>>[
      RegistryMergeSide(label: RegistryReconciler.baseLabel, records: base.records),
      for (final (path, reg) in valid) RegistryMergeSide(label: _nameOf(path), records: reg.users),
    ];
    final merge = _reconciler.merge(sides: sides);

    // The merge result keeps the authors' per-record signatures; only the
    // whole-file signature is re-stamped under the owner's key (§7.1). The
    // owner_user_id and version are carried from the winning (latest) file.
    final sorted = [...valid]..sort((a, b) => a.$2.revision.compareTo(b.$2.revision));
    final winner = sorted.last.$2;
    final unsigned = UserRegistry(version: winner.version, revision: base.revision, parent: base.revision, ownerUserId: winner.ownerUserId, users: merge.merged, signature: '');
    final toDelete = [
      for (final (path, _) in valid)
        if (path != canonical) path,
    ];
    // §7.1: the merged revision must not go backwards relative to the
    // accepted known-good revision either.
    final knownGood = _knownGoodRevision('users.json');
    final maxInput = _maxRevision([for (final v in valid) v.$2.revision, ?knownGood]);
    return _ReconcilePlan<UserRegistry>(
      mode: 'merge',
      registry: unsigned,
      decisions: merge.decisions,
      toDelete: toDelete,
      rejectedFiles: rejected,
      newParent: base.revision,
      maxInput: maxInput,
    );
  }

  // --- Reconcile: devices --------------------------------------------------

  _ReconcilePlan<DeviceRegistry> _reconcileDevices(String root, String userId, List<(String, DeviceRegistry)> valid, List<String> rejected) {
    final canonical = _deviceCanonicalPath(root, userId);
    if (valid.isEmpty) {
      return _ReconcilePlan<DeviceRegistry>(mode: 'noop', rejectedFiles: rejected, note: 'no valid devices/$userId.json candidate');
    }
    if (valid.length == 1) {
      final (path, reg) = valid.single;
      final stale = _staleVersusKnownGood('devices/$userId.json', reg.revision);
      if (stale != null) {
        _log.warning('rejected ${_nameOf(path)}: $stale');
        return _ReconcilePlan<DeviceRegistry>(mode: 'noop', rejectedFiles: [...rejected, path], note: stale);
      }
      return _ReconcilePlan<DeviceRegistry>(
        mode: 'adopt',
        reportMode: 'fast-path',
        registry: reg,
        sourcePath: path,
        toDelete: [
          for (final v in valid)
            if (v.$1 != canonical) v.$1,
        ],
        rejectedFiles: rejected,
      );
    }
    // (Different users' device files never collide — unique file names, §7
    // — so every multi-candidate case here is same-user and mergeable.)
    final base = _mergeBase<DeviceRecord, DeviceRegistry>(valid, 'devices/$userId.json', DeviceRegistry.fromWireMap, (file) => file.devices, (file) => file.revision);
    final sides = <RegistryMergeSide<DeviceRecord>>[
      RegistryMergeSide(label: RegistryReconciler.baseLabel, records: base.records),
      for (final (path, reg) in valid) RegistryMergeSide(label: _nameOf(path), records: reg.devices),
    ];
    final merge = _reconciler.merge(sides: sides);

    final sorted = [...valid]..sort((a, b) => a.$2.revision.compareTo(b.$2.revision));
    final winner = sorted.last.$2;
    final unsigned = DeviceRegistry(version: winner.version, revision: base.revision, parent: base.revision, userId: winner.userId, devices: merge.merged, signature: '');
    final toDelete = [
      for (final (path, _) in valid)
        if (path != canonical) path,
    ];
    // §7.1: the merged revision must not go backwards relative to the
    // accepted known-good revision either.
    final knownGood = _knownGoodRevision('devices/$userId.json');
    final maxInput = _maxRevision([for (final v in valid) v.$2.revision, ?knownGood]);
    return _ReconcilePlan<DeviceRegistry>(
      mode: 'merge',
      registry: unsigned,
      decisions: merge.decisions,
      toDelete: toDelete,
      rejectedFiles: rejected,
      newParent: base.revision,
      maxInput: maxInput,
    );
  }

  /// Uses a parseable known-good entry as merge base, otherwise the oldest
  /// candidate. Malformed cache entries are ignored.
  ({List<T> records, Hlc revision}) _mergeBase<T extends RegistryRecord, F>(
    List<(String, F)> valid,
    String cacheKey,
    F Function(Map<String, dynamic> wire) parse,
    List<T> Function(F) recordsOf,
    Hlc Function(F) revisionOf,
  ) {
    final baseEntry = _cache.get(cacheKey);
    if (baseEntry != null) {
      try {
        final baseFile = parse(baseEntry.wire);
        return (records: recordsOf(baseFile), revision: revisionOf(baseFile));
      } on FormatException catch (e) {
        _log.warning('known-good $cacheKey is not a v2 registry, ignoring it as a merge base: $e');
      }
    }
    final sorted = [...valid]..sort((a, b) => revisionOf(a.$2).compareTo(revisionOf(b.$2)));
    final smallest = sorted.first.$2;
    return (records: recordsOf(smallest), revision: revisionOf(smallest));
  }

  // --- Commit --------------------------------------------------------------

  Future<RegistryReconcileReport> _commitRegistry<R>(
    String canonical,
    _ReconcilePlan<R> plan, {
    required Hlc Function(R) revisionOf,
    required String Function(R) authorityIdOf,
    required String Function(R) unauthorizedNoteOf,
    required Future<({Hlc revision, String content})> Function(R registry, Hlc revision, Hlc? parent) signMerged,
  }) async {
    if (plan.mode == 'noop') {
      return RegistryReconcileReport(mode: 'noop', merged: false, newRevision: null, rejectedFiles: plan.rejectedFiles, note: plan.note);
    }
    final registry = plan.registry;
    if (registry == null) {
      throw StateError('${plan.mode} registry plan has no registry');
    }
    if (plan.mode == 'adopt') {
      final source = plan.sourcePath!;
      if (source != canonical) {
        await _fileSystem.renameFileOrDirectory(source, canonical);
      }
      final removed = await _deleteAll(plan.toDelete);
      return RegistryReconcileReport(
        mode: plan.reportMode ?? 'fast-path',
        merged: source != canonical,
        newRevision: revisionOf(registry).toKey(),
        rejectedFiles: plan.rejectedFiles,
        droppedFiles: plan.droppedFiles,
        removedFiles: removed,
        note: plan.note,
      );
    }
    if (plan.mode != 'merge') {
      throw StateError('unknown registry plan mode: ${plan.mode}');
    }
    if (!_isAuthority(authorityIdOf(registry))) {
      return RegistryReconcileReport(
        mode: 'three-way',
        merged: false,
        newRevision: null,
        rejectedFiles: plan.rejectedFiles,
        decisions: plan.decisions,
        note: unauthorizedNoteOf(registry),
      );
    }
    final signed = await signMerged(registry, _hlcService.receive(plan.maxInput!), plan.newParent);
    await _atomicWrite(canonical, signed.content);
    final removed = await _deleteAll(plan.toDelete);
    return RegistryReconcileReport(
      mode: 'three-way',
      merged: true,
      newRevision: signed.revision.toKey(),
      rejectedFiles: plan.rejectedFiles,
      removedFiles: removed,
      decisions: plan.decisions,
    );
  }

  Future<({Hlc revision, String content})> _signMergedUsers(UserRegistry registry, Hlc revision, Hlc? parent) async {
    final unsigned = UserRegistry(version: registry.version, revision: revision, parent: parent, ownerUserId: registry.ownerUserId, users: registry.users, signature: '');
    final key = await _userService.identityPrivateKeyFor(_vaultId!, registry.ownerUserId);
    final signed = await _signing.signUserFileOnly(unsigned, ownerPrivateKey: key);
    return (revision: signed.revision, content: jsonEncode(signed.toWireMap()));
  }

  Future<({Hlc revision, String content})> _signMergedDevices(DeviceRegistry registry, Hlc revision, Hlc? parent) async {
    final unsigned = DeviceRegistry(version: registry.version, revision: revision, parent: parent, userId: registry.userId, devices: registry.devices, signature: '');
    final key = await _userService.identityPrivateKeyFor(_vaultId!, registry.userId);
    final signed = await _signing.signDeviceFileOnly(unsigned, userPrivateKey: key);
    return (revision: signed.revision, content: jsonEncode(signed.toWireMap()));
  }

  /// Whether the local identity is the signing authority for [userId].
  bool _isAuthority(String userId) => _identity?.userId == userId;

  /// Writes a sibling temporary file, then atomically replaces the target.
  Future<void> _atomicWrite(String target, String content) async {
    final tmp = '$target.tmp';
    await _fileSystem.writeFile(tmp, content);
    await _fileSystem.renameFileOrDirectory(tmp, target);
  }

  Future<List<String>> _deleteAll(List<String> paths) async {
    final removed = <String>[];
    for (final path in paths) {
      if (await _fileSystem.fileExists(path)) {
        await _fileSystem.deleteFile(path);
        removed.add(path);
      }
    }
    return removed;
  }

  /// Updates the known-good cache only from a fully verified canonical file.
  /// Unverified shared content cannot establish keys or a merge base.
  Future<void> _refreshUserCache(String root) async {
    final path = _usersCanonicalPath(root);
    if (!await _fileSystem.fileExists(path)) return;
    final r = await _loadUserCandidate(path);
    if (r.registry == null) {
      _log.warning('canonical users.json is not verified, known-good cache kept: ${r.reason}');
      return;
    }
    final reg = r.registry!;
    _cache.put('users.json', reg.toWireMap(), reg.revision.toKey());
    _lastVerifiedUserRegistry = reg;
  }

  Future<void> _refreshDeviceCache(String root, String userId) async {
    final path = _deviceCanonicalPath(root, userId);
    if (!await _fileSystem.fileExists(path)) return;
    final r = await _loadDeviceCandidate(path, userId);
    if (r.registry == null) {
      _log.warning('canonical devices/$userId.json is not verified, known-good cache kept: ${r.reason}');
      return;
    }
    final reg = r.registry!;
    _cache.put('devices/$userId.json', reg.toWireMap(), reg.revision.toKey());
  }

  // --- Load ----------------------------------------------------------------

  @override
  Future<UserRegistry?> loadUserRegistry() async {
    _requireActive();
    final root = _vaultRootPath!;
    await _ensureCacheLoaded();
    await _refreshIdentity();
    final path = _usersCanonicalPath(root);
    if (!await _fileSystem.fileExists(path)) return null;
    final r = await _loadUserCandidate(path);
    if (r.registry == null) {
      _log.warning('canonical users.json is invalid: ${r.reason}');
      return null;
    }
    return r.registry;
  }

  @override
  Future<DeviceRegistry?> loadDeviceRegistry(String userId) async {
    _requireActive();
    final root = _vaultRootPath!;
    await _ensureCacheLoaded();
    await _refreshIdentity();
    // Absent devices/<userId>.json is "no device registry" (mirroring
    // [loadUserRegistry]), not an error: production readFile throws on a
    // missing file, and a vault may legitimately have a users registry
    // without any device registry yet.
    final path = _deviceCanonicalPath(root, userId);
    if (!await _fileSystem.fileExists(path)) return null;
    final r = await _loadDeviceCandidate(path, userId);
    if (r.registry == null) {
      _log.warning('canonical devices/$userId.json is invalid: ${r.reason}');
      return null;
    }
    return r.registry;
  }

  // --- Operations (§5, §7) ---------------------------------------------------

  /// The shared prologue of every registry mutation: activation, known-good
  /// cache, identity refresh, and the operator (local identity) resolution.
  /// Every mutation is signed by the operator, so there is no mutation without
  /// a local identity.
  Future<(String root, String operatorId)> _prepareMutation() async {
    _requireActive();
    final root = _vaultRootPath!;
    await _ensureCacheLoaded();
    await _refreshIdentity();
    final operatorId = _identity?.userId;
    if (operatorId == null) {
      throw RegistryError(RegistryErrorReason.noLocalIdentity, 'no local identity; cannot sign the registry');
    }
    return (root, operatorId);
  }

  /// The base64url identity **private** key of the operator, resolved through
  /// [IUserService] (the identity was refreshed into its in-memory state by
  /// [_prepareMutation], so no extra disk read happens here).
  Future<String> _operatorPrivateKey(String operatorId) => _userService.identityPrivateKeyFor(_vaultId!, operatorId);

  /// Loads the canonical `users.json` for a mutation: `null` when the file is
  /// absent; a present-but-invalid/unverifiable file throws
  /// [RegistryErrorReason.canonicalInvalid] with [refusingMessage] — §9: an
  /// invalid canonical file is never overwritten (non-destructive).
  Future<UserRegistry?> _loadUserRegistryForMutation(String root, {required String refusingMessage}) async {
    if (!await _fileSystem.fileExists(_usersCanonicalPath(root))) return null;
    final current = await loadUserRegistry();
    if (current == null) {
      throw RegistryError(RegistryErrorReason.canonicalInvalid, refusingMessage);
    }
    return current;
  }

  /// The device-registry counterpart of [_loadUserRegistryForMutation].
  Future<DeviceRegistry?> _loadDeviceRegistryForMutation(String root, String userId, {required String refusingMessage}) async {
    if (!await _fileSystem.fileExists(_deviceCanonicalPath(root, userId))) return null;
    final current = await loadDeviceRegistry(userId);
    if (current == null) {
      throw RegistryError(RegistryErrorReason.canonicalInvalid, refusingMessage);
    }
    return current;
  }

  /// The shared commit of a user-registry mutation (§5, §7.1): stamps the next
  /// revision from the loaded [current] state, re-signs the whole file under
  /// the owner's key, writes it atomically, and refreshes the known-good cache
  /// from the verified canonical file. The record list (with the authors'
  /// per-record signatures) is built by the caller, after its own guards.
  Future<UserRegistry> _commitUserRegistry(
    String root, {
    required UserRegistry current,
    required List<UserRecord> users,
    required String ownerKey,
    required bool isBootstrap,
  }) async {
    final newRevision = _hlcService.receive(current.revision);
    final unsignedFile = UserRegistry(
      version: 2,
      revision: newRevision,
      parent: isBootstrap ? null : current.revision,
      ownerUserId: current.ownerUserId,
      users: users,
      signature: '',
    );
    final signedFile = await _signing.signUserFileOnly(unsignedFile, ownerPrivateKey: ownerKey);
    await _atomicWrite(_usersCanonicalPath(root), jsonEncode(signedFile.toWireMap()));
    await _refreshUserCache(root);
    return signedFile;
  }

  /// The device-registry counterpart of [_commitUserRegistry]: the owning
  /// user's key signs the whole file (§7.1).
  Future<DeviceRegistry> _commitDeviceRegistry(
    String root, {
    required DeviceRegistry current,
    required List<DeviceRecord> devices,
    required String userKey,
    required bool isBootstrap,
  }) async {
    final newRevision = _hlcService.receive(current.revision);
    final unsignedFile = DeviceRegistry(version: 2, revision: newRevision, parent: isBootstrap ? null : current.revision, userId: current.userId, devices: devices, signature: '');
    final signedFile = await _signing.signDeviceFileOnly(unsignedFile, userPrivateKey: userKey);
    await _atomicWrite(_deviceCanonicalPath(root, current.userId), jsonEncode(signedFile.toWireMap()));
    await _refreshDeviceCache(root, current.userId);
    return signedFile;
  }

  @override
  Future<UserRegistry> addUser({required String userId, required String name, required String publicKey, List<String> permissions = const []}) async {
    final (root, operatorId) = await _prepareMutation();

    final current = await _loadUserRegistryForMutation(root, refusingMessage: 'canonical users.json is absent or fails verification; refusing to overwrite it');
    final isBootstrap = current == null;
    if (isBootstrap && userId != operatorId) {
      // §3.1: vault creation establishes the local user as the owner.
      throw ArgumentError.value(userId, 'userId', 'the first user of a vault must be the local identity ($operatorId)');
    }
    final effective = current ?? UserRegistry(version: 2, revision: _zeroHlc, parent: null, ownerUserId: operatorId, users: const [], signature: '');
    if (operatorId != effective.ownerUserId) {
      throw RegistryError(RegistryErrorReason.notOwner, 'only the owner (${effective.ownerUserId}) administers users.json; local user is $operatorId');
    }
    if (!isBootstrap && userId == effective.ownerUserId) {
      // §5: the owner record is the vault trust root; it is not re-issued or
      // replaced by an ordinary user-registry update.
      throw ArgumentError.value(userId, 'userId', 'the owner record cannot be re-issued through addUser');
    }

    final ownerKey = await _operatorPrivateKey(operatorId);
    final now = _hlcService.now();
    final existing = effective.usersById[userId];
    // v2: the owner signs every users.json record (§5).
    final unsignedRecord = UserRecord(
      userId: userId,
      name: name,
      publicKey: publicKey,
      historicalKeys: const [],
      permissions: permissions,
      updatedAt: now,
      removedAt: null,
      signature: '',
    );
    final signedRecord = await _signing.signUserRecord(unsignedRecord, ownerKey);
    final users = [
      for (final u in effective.users)
        if (u.userId == userId) signedRecord else u,
      if (existing == null) signedRecord,
    ];
    return _commitUserRegistry(root, current: effective, users: users, ownerKey: ownerKey, isBootstrap: isBootstrap);
  }

  @override
  Future<UserRegistry> revokeUser(String userId) async {
    final (root, operatorId) = await _prepareMutation();
    final current =
        await _loadUserRegistryForMutation(root, refusingMessage: 'canonical users.json fails verification; refusing to overwrite it') ??
        (throw RegistryError(RegistryErrorReason.registryMissing, 'users.json absent; nothing to revoke'));
    if (operatorId != current.ownerUserId) {
      throw RegistryError(RegistryErrorReason.notOwner, 'only the owner (${current.ownerUserId}) administers users.json; local user is $operatorId');
    }
    final target = current.usersById[userId];
    if (target == null) throw ArgumentError.value(userId, 'userId', 'not present in users.json');
    if (userId == current.ownerUserId) {
      // §2/§5: the owner record is the vault trust root; it is never revoked
      // through an ordinary user-registry update.
      throw RegistryError(RegistryErrorReason.cannotRevokeOwner, 'cannot revoke the owner');
    }

    final ownerKey = await _operatorPrivateKey(operatorId);
    final now = _hlcService.now();
    // The owner re-issues the record with removedAt set (tombstone, §5);
    // revocation keeps the record (and its key history) as history.
    final tombstone = UserRecord(
      userId: target.userId,
      name: target.name,
      publicKey: target.publicKey,
      historicalKeys: target.historicalKeys,
      permissions: target.permissions,
      updatedAt: now,
      removedAt: now,
      signature: '',
    );
    final signedTomb = await _signing.signUserRecord(tombstone, ownerKey);
    final users = [
      for (final u in current.users)
        if (u.userId == userId) signedTomb else u,
    ];
    return _commitUserRegistry(root, current: current, users: users, ownerKey: ownerKey, isBootstrap: false);
  }

  @override
  Future<UserRegistry> rotateUserKey({required String userId, required String newPublicKey}) async {
    final (root, operatorId) = await _prepareMutation();

    // §2: the authorized key is a base64url Ed25519 public key (32 bytes).
    final List<int> decodedKey;
    try {
      decodedKey = base64UrlDecode(newPublicKey);
    } on FormatException {
      throw ArgumentError.value(newPublicKey, 'newPublicKey', 'must be base64url (sync-security-v2 §2)');
    }
    if (decodedKey.length != 32) {
      throw ArgumentError.value(newPublicKey, 'newPublicKey', 'must be a 32-byte Ed25519 public key (sync-security-v2 §2)');
    }

    final current =
        await _loadUserRegistryForMutation(root, refusingMessage: 'canonical users.json fails verification; refusing to overwrite it') ??
        (throw RegistryError(RegistryErrorReason.registryMissing, 'users.json absent; nothing to rotate'));
    if (operatorId != current.ownerUserId) {
      throw RegistryError(RegistryErrorReason.notOwner, 'only the owner (${current.ownerUserId}) administers users.json; local user is $operatorId');
    }
    final target = current.usersById[userId];
    if (target == null) throw ArgumentError.value(userId, 'userId', 'not present in users.json');
    if (userId == current.ownerUserId) {
      // §5: the owner key is the vault trust root; changing it requires a
      // separate trusted vault procedure, not an ordinary registry update.
      throw RegistryError(RegistryErrorReason.cannotRotateOwner, 'cannot rotate the owner record (§5: the owner key is not rotated by an ordinary user-registry update)');
    }
    if (target.isRemoved) {
      // §7.1: a revocation tombstone is terminal — rotation must not
      // resurrect a revoked identity.
      throw RegistryError(RegistryErrorReason.userRevoked, 'user $userId is revoked; rotation must not resurrect a tombstoned record (§7.1)');
    }

    final ownerKey = await _operatorPrivateKey(operatorId);
    final now = _hlcService.now();
    // §6.1: the owner authorizes the new current key and records the previous
    // key in historicalKeys (boundaries: the §6 `{}` placeholder). §6.4: the
    // previously accepted entries stay verifiable history under the recorded
    // key; §5: the owner signs the record and the whole file.
    final rotated = UserRecord(
      userId: target.userId,
      name: target.name,
      publicKey: newPublicKey,
      historicalKeys: [
        ...target.historicalKeys,
        {'publicKey': target.publicKey, 'boundaries': <String, dynamic>{}},
      ],
      permissions: target.permissions,
      updatedAt: now,
      removedAt: null,
      signature: '',
    );
    final signedRecord = await _signing.signUserRecord(rotated, ownerKey);
    final users = [
      for (final u in current.users)
        if (u.userId == userId) signedRecord else u,
    ];
    return _commitUserRegistry(root, current: current, users: users, ownerKey: ownerKey, isBootstrap: false);
  }

  @override
  Future<DeviceRegistry> addDevice({required String deviceId, required String name}) async {
    final (root, operatorId) = await _prepareMutation();
    // Only the owning user manages their own device file (§7).

    final current = await _loadDeviceRegistryForMutation(
      root,
      operatorId,
      refusingMessage: 'canonical devices/$operatorId.json is absent or fails verification; refusing to overwrite it',
    );
    final isBootstrap = current == null;
    final effective = current ?? DeviceRegistry(version: 2, revision: _zeroHlc, parent: null, userId: operatorId, devices: const [], signature: '');
    final userKey = await _operatorPrivateKey(operatorId);
    final now = _hlcService.now();
    final existing = effective.devicesById[deviceId];
    // v2: a device record is an allowlist entry with no key material (§2,
    // §7). The owning user is identified by the registry file, not by a
    // per-record field.
    final unsigned = DeviceRecord(deviceId: deviceId, name: name, addedAt: existing?.addedAt ?? now, updatedAt: now, removedAt: null, signature: '');
    final signed = await _signing.signDeviceRecord(unsigned, userKey);
    final devices = [
      for (final d in effective.devices)
        if (d.deviceId == deviceId) signed else d,
      if (existing == null) signed,
    ];
    return _commitDeviceRegistry(root, current: effective, devices: devices, userKey: userKey, isBootstrap: isBootstrap);
  }

  @override
  Future<DeviceRegistry> revokeDevice(String deviceId) async {
    final (root, operatorId) = await _prepareMutation();
    final current =
        await _loadDeviceRegistryForMutation(root, operatorId, refusingMessage: 'canonical devices/$operatorId.json fails verification; refusing to overwrite it') ??
        (throw RegistryError(RegistryErrorReason.registryMissing, 'devices/$operatorId.json absent; nothing to revoke'));
    final target = current.devicesById[deviceId];
    if (target == null) throw ArgumentError.value(deviceId, 'deviceId', 'not present in the device registry');

    final userKey = await _operatorPrivateKey(operatorId);
    final now = _hlcService.now();
    // §7.1: revocation tombstones the record; the device stays declared in
    // the signed registry so accepted history remains attributable.
    final tombstone = DeviceRecord(deviceId: target.deviceId, name: target.name, addedAt: target.addedAt, updatedAt: now, removedAt: now, signature: '');
    final signedTomb = await _signing.signDeviceRecord(tombstone, userKey);
    final devices = [
      for (final d in current.devices)
        if (d.deviceId == deviceId) signedTomb else d,
    ];
    return _commitDeviceRegistry(root, current: current, devices: devices, userKey: userKey, isBootstrap: false);
  }

  // --- Small helpers -------------------------------------------------------

  static const Hlc _zeroHlc = Hlc(physicalMs: 0, counter: 0, deviceId: '00000000');

  Hlc _maxRevision(Iterable<Hlc> revisions) => revisions.reduce((a, b) => a > b ? a : b);

  void _logReport(String what, RegistryReconcileReport report) {
    if (report.decisions.isNotEmpty) {
      _log.info('$what merge: ${report.decisions.map((d) => d.toString()).join('; ')}');
    }
    if (report.droppedFiles.isNotEmpty) {
      _log.warning('$what file-level LWW dropped: ${report.droppedFiles.map(_nameOf).join(', ')}');
    }
    if (report.note != null) {
      _log.info('$what reconcile: ${report.mode} — ${report.note}');
    }
  }
}

final class _ReconcilePlan<R> {
  const _ReconcilePlan({
    required this.mode,
    this.reportMode,
    this.registry,
    this.sourcePath,
    this.decisions = const [],
    this.toDelete = const [],
    this.rejectedFiles = const [],
    this.droppedFiles = const [],
    this.note,
    this.newParent,
    this.maxInput,
  });

  final String mode;
  final String? reportMode;
  final R? registry;
  final String? sourcePath;
  final List<RecordMergeDecision> decisions;
  final List<String> toDelete;
  final List<String> rejectedFiles;
  final List<String> droppedFiles;
  final String? note;
  final Hlc? newParent;
  final Hlc? maxInput;
}
