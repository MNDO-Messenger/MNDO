import 'dart:async';
import 'dart:convert';
import 'dart:math' as dart_math;

import 'package:flutter/foundation.dart';
import 'package:cryptography/cryptography.dart';
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';

import 'signal_store.dart';
import 'nostr_relay_service.dart';
import 'crypto_service.dart';
import 'master_binding_verifier.dart';
import 'account_session.dart';
import 'app_logger.dart';
import '../models/mndo_message_envelope.dart';
import '../models/verified_peer_identity.dart';

/// A non-blocking asynchronous mutex that serializes asynchronous closures.
class AsyncMutex {
  Future<void>? _last;

  Future<T> synchronize<T>(Future<T> Function() action) {
    final previous = _last;
    final completer = Completer<void>();
    _last = completer.future;

    return Future<T>(() async {
      if (previous != null) {
        try {
          await previous;
        } catch (_) {}
      }
      try {
        return await action();
      } finally {
        completer.complete();
        if (identical(_last, completer.future)) {
          _last = null;
        }
      }
    });
  }
}

/// Manages per-peer independent asynchronous mutexes to prevent concurrent
/// Double Ratchet state corruption during overlapping send, receive, or reset operations.
class PeerSessionLockManager {
  final Map<String, AsyncMutex> _peerLocks = {};

  Future<T> withPeerLock<T>(String peerKey, Future<T> Function() action) {
    final normalized = peerKey.toLowerCase();
    final lock = _peerLocks.putIfAbsent(normalized, () => AsyncMutex());
    return lock.synchronize(action);
  }

  @visibleForTesting
  bool hasActiveLock(String peerKey) {
    final normalized = peerKey.toLowerCase();
    final lock = _peerLocks[normalized];
    return lock != null && lock._last != null;
  }
}

class SignalMessagingService {
  final SignalStore signalStore;
  final NostrRelayService nostrService;
  final String masterPublicKeyHex;
  final SimpleKeyPair? masterKeyPair;
  final CryptoService cryptoService;
  final MasterBindingVerifier masterBindingVerifier;
  final int sessionGeneration;

  final PeerSessionLockManager _lockManager = PeerSessionLockManager();

  PeerSessionLockManager get lockManager => _lockManager;

  Future<T> withPeerLock<T>(String peerKey, Future<T> Function() action) =>
      _lockManager.withPeerLock(peerKey, action);

  final Map<String, IdentityKey> _pendingUntrustedIdentities = {};
  final Map<String, PreKeyBundle> _pendingPreKeyBundles = {};

  bool isIdentityBlocked(String peerNostrPubKey) =>
      _pendingUntrustedIdentities.containsKey(peerNostrPubKey);
  IdentityKey? getPendingUntrustedKey(String peerNostrPubKey) =>
      _pendingUntrustedIdentities[peerNostrPubKey];

  @visibleForTesting
  void markIdentityBlockedForTesting(
    String peerNostrPubKey, [
    IdentityKey? key,
  ]) {
    _pendingUntrustedIdentities[peerNostrPubKey] =
        key ?? generateIdentityKeyPair().getPublicKey();
  }

  /// Authoritative check: can we send an end-to-end encrypted message to [peerNostrPubKey]?
  /// Returns true only if:
  /// 1. The service is not disposed and session generation is active
  /// 2. The peer's identity key is trusted (not blocked in _pendingUntrustedIdentities)
  /// 3. An active Signal Double Ratchet session exists in the store
  Future<bool> canSendToPeer(String peerNostrPubKey) async {
    if (_isDisposed || !AccountSession.isGenerationValid(sessionGeneration)) {
      return false;
    }
    if (isIdentityBlocked(peerNostrPubKey)) return false;
    final address = SignalProtocolAddress(peerNostrPubKey, 1);
    return await signalStore.containsSession(address);
  }

  /// Callback triggered whenever a peer's identity key changes (either during outbound session
  /// establishment or inbound message decryption), allowing the chat provider and UI to alert the user.
  void Function(String peerNostrPubKey)? onIdentityKeyChanged;

  SignalMessagingService({
    required this.signalStore,
    required this.nostrService,
    required this.masterPublicKeyHex,
    this.masterKeyPair,
    CryptoService? cryptoService,
    MasterBindingVerifier? masterBindingVerifier,
    this.onIdentityKeyChanged,
    int? sessionGeneration,
  }) : cryptoService = cryptoService ?? CryptoService(),
       masterBindingVerifier =
           masterBindingVerifier ??
           MasterBindingVerifier(cryptoService: cryptoService),
       sessionGeneration =
           sessionGeneration ?? AccountSession.currentGeneration;

  Timer? _rebroadcastDebounceTimer;
  Timer? _periodicReplenishmentTimer;
  bool _isDisposed = false;

  bool get isDisposed => _isDisposed;
  bool get isActive =>
      !_isDisposed && AccountSession.isGenerationValid(sessionGeneration);

  void _ensureActive() {
    if (_isDisposed || !AccountSession.isGenerationValid(sessionGeneration)) {
      throw StateError(
        'SignalMessagingService is disposed or session generation is stale '
        '(bound: $sessionGeneration, current: ${AccountSession.currentGeneration}).',
      );
    }
  }

  Future<VerifiedPeerIdentity?> getVerifiedPeerIdentity(
    String nostrPubKeyHex,
  ) async {
    _ensureActive();
    return signalStore.getVerifiedPeerIdentity(nostrPubKeyHex);
  }

  Future<void> saveVerifiedPeerIdentity(VerifiedPeerIdentity identity) async {
    _ensureActive();
    await signalStore.saveVerifiedPeerIdentity(identity);
  }

  @visibleForTesting
  Timer? get rebroadcastDebounceTimer => _rebroadcastDebounceTimer;

  @visibleForTesting
  Timer? get periodicReplenishmentTimer => _periodicReplenishmentTimer;

  /// Default MNDO rotation policy for Signed PreKeys (7 days, aligned with X3DH recommended periodic rotation).
  static const Duration defaultSignedPreKeyRotationInterval = Duration(days: 7);

  /// Default retention grace period for previous Signed PreKeys (14 days from retirement).
  /// This ensures in-flight handshakes from peers using the previous bundle can still decrypt.
  static const Duration defaultSignedPreKeyRetentionPeriod = Duration(days: 14);

  @visibleForTesting
  Duration? signedPreKeyRotationIntervalOverride;

  @visibleForTesting
  Duration? signedPreKeyRetentionPeriodOverride;

  Duration get signedPreKeyRotationInterval =>
      signedPreKeyRotationIntervalOverride ??
      defaultSignedPreKeyRotationInterval;

  Duration get signedPreKeyRetentionPeriod =>
      signedPreKeyRetentionPeriodOverride ?? defaultSignedPreKeyRetentionPeriod;

  /// Checks whether the active Signed PreKey has expired and requires rotation.
  Future<bool> isSignedPreKeyRotationDue() async {
    if (_isDisposed || !isActive) return false;
    _ensureActive();
    final currentId = await signalStore.getCurrentSignedPreKeyId();
    _ensureActive();
    SignedPreKeyRecord? currentKey;
    if (currentId != null) {
      try {
        currentKey = await signalStore.loadSignedPreKey(currentId);
      } catch (_) {}
    }
    if (currentKey == null) {
      final keys = await signalStore.loadSignedPreKeys();
      _ensureActive();
      if (keys.isEmpty) return false;
      final nonRetired = <SignedPreKeyRecord>[];
      for (final k in keys) {
        if (await signalStore.getSignedPreKeyRetiredAt(k.id) == null) {
          nonRetired.add(k);
        }
      }
      if (nonRetired.isEmpty) return true;
      nonRetired.sort((a, b) => b.id.compareTo(a.id));
      currentKey = nonRetired.first;
    }
    final creation = DateTime.fromMillisecondsSinceEpoch(
      currentKey.timestamp.toInt(),
    );
    return DateTime.now().difference(creation) >= signedPreKeyRotationInterval;
  }

  /// Deletes old private signed prekeys whose post-retirement retention grace period has expired,
  /// preserving forward secrecy and compromise containment while retaining previous
  /// signed prekeys for in-flight handshakes (AC-03, AC-04, AC-05, AC-10).
  ///
  /// CRITICAL: Any key that is not retired (retiredAt == null) must NEVER be pruned,
  /// regardless of its creation timestamp (AC-02, AC-10).
  Future<void> pruneExpiredSignedPreKeys({int? activeKeyId}) async {
    if (_isDisposed || !isActive) return;
    _ensureActive();
    final keys = await signalStore.loadSignedPreKeys();
    _ensureActive();
    if (keys.length <= 1) return; // Always keep at least the active key

    final now = DateTime.now();
    for (final key in keys) {
      if (key.id == activeKeyId) continue;

      // Measure grace period strictly from explicit retirement timestamp.
      // Unretired keys (active or candidate pending) must NEVER be pruned.
      final retiredAt = await signalStore.getSignedPreKeyRetiredAt(key.id);
      _ensureActive();
      if (retiredAt == null) continue;

      final elapsed = now.difference(retiredAt);
      if (elapsed >= signedPreKeyRetentionPeriod) {
        AppLogger.info(
          '[SIGNAL] Pruning expired private signed prekey id=${key.id} (retired ${elapsed.inDays} days ago)',
        );
        _ensureActive();
        await signalStore.removeSignedPreKey(key.id);
        _ensureActive();
      }
    }
  }

  /// Check local unused OTPKs and automatically replenish to Nostr when pool drops below threshold (Target #3),
  /// when [forceRebroadcast] is requested (e.g., after session handshake / one-time key consumption),
  /// or when the Signed PreKey has reached its rotation interval.
  Future<void> checkAndReplenishPreKeys({
    IdentityKeyPair? signalIdentityKeyPair,
    int? signalRegistrationId,
    bool forceRebroadcast = false,
    bool forceRotateSignedPreKey = false,
  }) async {
    if (_isDisposed || !isActive) return;
    final keyPair = signalIdentityKeyPair ?? signalStore.localIdentityKeyPair;
    final regId = signalRegistrationId ?? signalStore.localRegistrationId;
    final count = await signalStore.getPreKeyCount();
    if (_isDisposed || !isActive) return;

    final rotationDue =
        forceRotateSignedPreKey || await isSignedPreKeyRotationDue();
    if (count < 25 || forceRebroadcast || rotationDue) {
      AppLogger.debug(
        "PreKeys pool check (count: $count, force: $forceRebroadcast, rotationDue: $rotationDue). Replenishing/broadcasting...",
      );
      await generateAndBroadcastPreKeys(keyPair, regId, rotationDue);
    }
  }

  /// Debounced replenishment trigger called whenever an inbound PreKeySignalMessage
  /// is successfully decrypted and consumes a one-time prekey from the local store.
  void schedulePostConsumptionReplenishment([
    Duration delay = const Duration(seconds: 5),
  ]) {
    final sessionGen = AccountSession.currentGeneration;
    _rebroadcastDebounceTimer?.cancel();
    _rebroadcastDebounceTimer = Timer(delay, () async {
      if (_isDisposed || !AccountSession.isGenerationValid(sessionGen)) {
        AppLogger.info(
          '[SIGNAL] Post-consumption replenishment dropped: service disposed or stale session',
        );
        return;
      }
      try {
        await checkAndReplenishPreKeys(forceRebroadcast: true);
      } catch (e) {
        AppLogger.warning(
          'Error during post-consumption prekey replenishment: $e',
        );
      }
    });
  }

  /// Start periodic replenishment timer to ensure keys stay healthy during active sessions.
  void startPeriodicReplenishment([
    Duration interval = const Duration(minutes: 15),
  ]) {
    final sessionGen = AccountSession.currentGeneration;
    _periodicReplenishmentTimer?.cancel();
    _periodicReplenishmentTimer = Timer.periodic(interval, (_) async {
      if (_isDisposed || !AccountSession.isGenerationValid(sessionGen)) {
        _periodicReplenishmentTimer?.cancel();
        _periodicReplenishmentTimer = null;
        return;
      }
      try {
        await checkAndReplenishPreKeys();
      } catch (e) {
        AppLogger.warning('Periodic prekey replenishment check error: $e');
      }
    });
  }

  /// Stop periodic replenishment and pending debounce timers.
  void stopPeriodicReplenishment() {
    _periodicReplenishmentTimer?.cancel();
    _periodicReplenishmentTimer = null;
    _rebroadcastDebounceTimer?.cancel();
    _rebroadcastDebounceTimer = null;
  }

  /// Cleanly invalidates the SignalMessagingService instance on account logout or session teardown.
  void dispose() {
    _isDisposed = true;
    stopPeriodicReplenishment();
    _pendingUntrustedIdentities.clear();
    _pendingPreKeyBundles.clear();
  }

  bool _isBroadcastingPrekeys = false;
  bool _hasRegisteredReadyListener = false;

  Future<bool> generateAndBroadcastPreKeys([
    IdentityKeyPair? signalIdentityKeyPair,
    int? signalRegistrationId,
    bool forceRotateSignedPreKey = false,
  ]) async {
    _ensureActive();
    final keyPair = signalIdentityKeyPair ?? signalStore.localIdentityKeyPair;
    final regId = signalRegistrationId ?? signalStore.localRegistrationId;

    if (_isBroadcastingPrekeys) return false;
    _isBroadcastingPrekeys = true;
    try {
      // 1. Signed PreKey Lifecycle: PENDING -> Broadcast -> CURRENT -> Retire Previous
      SignedPreKeyRecord signedPreKey;
      _ensureActive();
      final existingSignedPreKeys = await signalStore.loadSignedPreKeys();
      _ensureActive();

      final currentId = await signalStore.getCurrentSignedPreKeyId();
      _ensureActive();

      SignedPreKeyRecord? currentKey;
      if (currentId != null) {
        try {
          currentKey = await signalStore.loadSignedPreKey(currentId);
        } catch (_) {}
      }

      if (currentKey == null && existingSignedPreKeys.isNotEmpty) {
        // Fallback: pick highest unretired key
        final unretired = <SignedPreKeyRecord>[];
        for (final k in existingSignedPreKeys) {
          if (await signalStore.getSignedPreKeyRetiredAt(k.id) == null) {
            unretired.add(k);
          }
        }
        if (unretired.isNotEmpty) {
          unretired.sort((a, b) => b.id.compareTo(a.id));
          currentKey = unretired.first;
        }
      }

      int candidateKeyId;
      bool isRotation = false;

      if (currentKey == null) {
        // Initial generation: SPK 1
        candidateKeyId = 1;
        if (await signalStore.containsSignedPreKey(1)) {
          signedPreKey = await signalStore.loadSignedPreKey(1);
        } else {
          signedPreKey = generateSignedPreKey(keyPair, 1);
          _ensureActive();
          await signalStore.storeSignedPreKey(1, signedPreKey);
        }
        await signalStore.setSignedPreKeyPending(1);
        _ensureActive();
      } else {
        final creation = DateTime.fromMillisecondsSinceEpoch(
          currentKey.timestamp.toInt(),
        );
        final age = DateTime.now().difference(creation);
        final needsRotation =
            forceRotateSignedPreKey || age >= signedPreKeyRotationInterval;

        if (needsRotation) {
          isRotation = true;
          // Check if an unconfirmed PENDING key already exists from a prior failed broadcast
          SignedPreKeyRecord? pendingKey;
          for (final k in existingSignedPreKeys) {
            if (k.id > currentKey.id &&
                await signalStore.getSignedPreKeyRetiredAt(k.id) == null) {
              final status = await signalStore.getSignedPreKeyStatus(k.id);
              if (status == 'pending') {
                pendingKey = k;
                break;
              }
            }
          }

          if (pendingKey != null) {
            candidateKeyId = pendingKey.id;
            signedPreKey = pendingKey;
            AppLogger.info(
              '[SIGNAL] Reusing existing PENDING Signed PreKey id=$candidateKeyId for broadcast retry',
            );
          } else {
            final maxExistingId = existingSignedPreKeys
                .map((k) => k.id)
                .fold<int>(0, (prev, id) => id > prev ? id : prev);
            final nextId = maxExistingId + 1;
            candidateKeyId = nextId;

            AppLogger.info(
              '[SIGNAL] Rotating Signed PreKey: current ${currentKey.id} -> candidate $nextId (age: ${age.inHours}h, force: $forceRotateSignedPreKey)',
            );
            signedPreKey = generateSignedPreKey(keyPair, nextId);
            _ensureActive();
            await signalStore.storeSignedPreKey(nextId, signedPreKey);
            await signalStore.setSignedPreKeyPending(nextId);
            _ensureActive();
          }

          // CRITICAL: currentKey and previous keys are NOT retired yet!
          // They remain active and unretired until broadcast succeeds (AC-08, AC-09).
        } else {
          candidateKeyId = currentKey.id;
          signedPreKey = currentKey;
        }
      }

      // 2. Intelligent PreKey Top-Up (Reconciled threshold to 25)
      final currentPreKeyCount = await signalStore.getPreKeyCount();
      _ensureActive();

      if (currentPreKeyCount < 25) {
        final maxId = await signalStore.getMaxPreKeyId();
        _ensureActive();
        final amountToGenerate = 50 - currentPreKeyCount;

        final newPreKeys = generatePreKeys(maxId + 1, amountToGenerate);
        for (final preKey in newPreKeys) {
          _ensureActive();
          await signalStore.storePreKey(preKey.id, preKey);
          _ensureActive();
        }
        AppLogger.info(
          "PreKey pool was low ($currentPreKeyCount). Generated $amountToGenerate new keys.",
        );
      } else {
        AppLogger.debug(
          "PreKey pool is healthy ($currentPreKeyCount). Skipping generation.",
        );
      }

      // 3. Fetch all currently available PreKeys
      _ensureActive();
      final allAvailablePreKeys = await signalStore.getAllPreKeys();
      _ensureActive();

      final identityPubBase64 = base64Encode(
        keyPair.getPublicKey().serialize(),
      );

      final signedPreKeyMap = {
        'id': signedPreKey.id,
        'pubKey': base64Encode(signedPreKey.getKeyPair().publicKey.serialize()),
        'signature': base64Encode(signedPreKey.signature),
      };

      // Older app versions reject a bundle in which a one-time prekey has the
      // same id as the signed prekey, so leave that one out.
      final oneTimePreKeysMap = allAvailablePreKeys
          .where((pk) => pk.id != signedPreKey.id)
          .map(
            (pk) => {
              'id': pk.id,
              'pubKey': base64Encode(pk.getKeyPair().publicKey.serialize()),
            },
          )
          .toList();

      final candidateEpoch = await signalStore.getNextLocalBundleEpoch();
      _ensureActive();

      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final issuedAt = nowMs;
      final expiresAt = nowMs + const Duration(days: 14).inMilliseconds;
      String? masterBindingSig;
      if (masterKeyPair != null && nostrService.publicHex.isNotEmpty) {
        _ensureActive();
        masterBindingSig = await cryptoService.signBundleBindingTokenV3(
          masterKeyPair: masterKeyPair!,
          nostrPubKeyHex: nostrService.publicHex,
          masterKeyHex: masterPublicKeyHex,
          signalIdentityPubBase64: identityPubBase64,
          registrationId: regId,
          bundleEpoch: candidateEpoch,
          issuedAt: issuedAt,
          expiresAt: expiresAt,
          signedPreKeyId: signedPreKey.id,
          signedPreKeyPubBase64: signedPreKeyMap['pubKey'] as String,
          signedPreKeySigBase64: signedPreKeyMap['signature'] as String,
          oneTimePreKeys: oneTimePreKeysMap,
          version: 3,
        );
        _ensureActive();
      }

      final payload = {
        'bundleVersion': 3,
        'masterKey': masterPublicKeyHex,
        'registrationId': regId,
        'identityPubKey': identityPubBase64,
        'masterBindingSig': ?masterBindingSig,
        'bundleEpoch': candidateEpoch,
        'issuedAt': issuedAt,
        'expiresAt': expiresAt,
        'timestamp': nowMs,
        'signedPreKey': signedPreKeyMap,
        'oneTimePreKeys': oneTimePreKeysMap,
      };

      _ensureActive();
      final ok = await nostrService.broadcastPreKeyBundle(
        masterPublicKeyHex,
        payload,
        sessionGen: sessionGeneration,
      );
      _ensureActive();

      if (ok) {
        // Broadcast confirmed! Commit candidate epoch and key as CURRENT
        await signalStore.commitLocalBundleEpoch(candidateEpoch);
        _ensureActive();
        await signalStore.setCurrentSignedPreKeyId(candidateKeyId);
        _ensureActive();

        // If this was a rotation, retire previous keys NOW (AC-11)
        if (isRotation) {
          final now = DateTime.now();
          final allKeys = await signalStore.loadSignedPreKeys();
          _ensureActive();
          for (final prev in allKeys) {
            if (prev.id != candidateKeyId) {
              final retired = await signalStore.getSignedPreKeyRetiredAt(
                prev.id,
              );
              _ensureActive();
              if (retired == null) {
                AppLogger.info(
                  '[SIGNAL] Retiring superseded Signed PreKey id=${prev.id} after confirmed publication of id=$candidateKeyId',
                );
                await signalStore.markSignedPreKeyRetired(prev.id, now);
                _ensureActive();
              }
            }
          }
        }

        // Prune expired private signed prekeys past the retention grace period
        await pruneExpiredSignedPreKeys(activeKeyId: candidateKeyId);
        _ensureActive();
      } else {
        AppLogger.warning(
          '[SIGNAL] PreKey broadcast failed. Candidate Signed PreKey id=$candidateKeyId remains PENDING; previous active key retains CURRENT status.',
        );
        if (!_hasRegisteredReadyListener) {
          _hasRegisteredReadyListener = true;
          nostrService.addOnReadyListener(() {
            generateAndBroadcastPreKeys(keyPair, regId);
          });
        }
      }
      return ok;
    } finally {
      _isBroadcastingPrekeys = false;
    }
  }

  Future<bool> hasSignalSession(String nostrPubKey) async {
    _ensureActive();
    return await signalStore.containsSession(
      SignalProtocolAddress(nostrPubKey, 1),
    );
  }

  Future<void> deleteSession(String nostrPubKey) async {
    _ensureActive();
    return withPeerLock(nostrPubKey, () async {
      _ensureActive();
      final address = SignalProtocolAddress(nostrPubKey, 1);
      await signalStore.deleteSession(address);
    });
  }

  /// Downloads the peer's key bundles and returns the newest one whose master
  /// signature, freshness and epoch are all valid.
  Future<(Map<String, dynamic> bundle, String masterPubKeyHex)?>
  _fetchVerifiedBundle(
    String recipientNostrPubKey, {
    String? masterPubKeyHex,
  }) async {
    final candidateBundles = await nostrService.fetchUserPrekeyCandidates(
      recipientNostrPubKey,
      masterPubKeyHex: masterPubKeyHex,
    );
    _ensureActive();
    if (candidateBundles.isEmpty) {
      AppLogger.info("No PreKey bundle found for user on network!");
      return null;
    }

    // Load persistent anti-rollback state for this peer (CRYPTO-PK-01)
    final storedPeerState = await signalStore.getPeerPreKeyState(
      recipientNostrPubKey,
    );
    _ensureActive();

    // Find the newest valid candidate (sorted by highest bundleEpoch descending)
    Map<String, dynamic>? selectedBundle;
    String? verifiedMasterKey;

    for (final candidate in candidateBundles) {
      _ensureActive();

      // 1. Verify pinned masterKey matches if expected
      if (masterPubKeyHex != null && masterPubKeyHex.isNotEmpty) {
        final bundleMasterKey = candidate['masterKey'] as String?;
        if (bundleMasterKey != masterPubKeyHex) {
          AppLogger.warning(
            "SECURITY ALERT: PreKey bundle candidate masterKey (${AppLogger.redactMasterKey(bundleMasterKey)}) does not match expected master key (${AppLogger.redactMasterKey(masterPubKeyHex)})! Skipping candidate.",
          );
          continue;
        }
      }

      final expectedMaster =
          masterPubKeyHex ?? (candidate['masterKey'] as String?);
      if (expectedMaster == null || expectedMaster.isEmpty) {
        AppLogger.warning(
          "SECURITY ALERT: PreKey bundle candidate for ${AppLogger.redactNostrKey(recipientNostrPubKey)} lacks master key association! Skipping candidate.",
        );
        continue;
      }

      // 2. Authoritative verification of candidate against anti-rollback state, freshness, and signature
      final bindingResult = await masterBindingVerifier.verifyPreKeyBundle(
        expectedMasterPubKeyHex: expectedMaster,
        recipientNostrPubKey: recipientNostrPubKey,
        bundleMap: candidate,
        eventAuthor: candidate['_eventAuthor'] as String?,
        storedEpoch: storedPeerState?.lastBundleEpoch,
        storedBundleHash: storedPeerState?.lastBundleHash,
      );
      _ensureActive();

      if (bindingResult.isValid) {
        selectedBundle = candidate;
        verifiedMasterKey = expectedMaster;
        AppLogger.debug(
          "Selected newest valid PreKey bundle candidate with epoch ${candidate['bundleEpoch']} for ${AppLogger.redactNostrKey(recipientNostrPubKey)}",
        );
        break; // Since candidateBundles is sorted by highest epoch descending, first valid is the highest!
      } else {
        AppLogger.warning(
          "SECURITY ALERT: PreKey bundle candidate rejected for ${AppLogger.redactNostrKey(recipientNostrPubKey)}: ${bindingResult.reason} (${bindingResult.errorMessage}).",
        );
      }
    }

    if (selectedBundle == null || verifiedMasterKey == null) {
      AppLogger.warning(
        "SECURITY ALERT: No valid PreKey bundle candidate could be verified for ${AppLogger.redactNostrKey(recipientNostrPubKey)}. Aborting session establishment.",
      );
      return null;
    }

    return (selectedBundle, verifiedMasterKey);
  }

  static const Duration _identityLookupCooldown = Duration(seconds: 30);
  final Map<String, Future<VerifiedPeerIdentity?>> _identityLookups = {};
  final Map<String, DateTime> _failedIdentityLookups = {};

  /// Looks up and verifies who a sender is without changing any session.
  /// Returns null when no valid key bundle can be found right now.
  Future<VerifiedPeerIdentity?> resolvePeerIdentity(String nostrPubKey) {
    final running = _identityLookups[nostrPubKey];
    if (running != null) return running;

    final now = DateTime.now();
    _failedIdentityLookups.removeWhere(
      (_, failedAt) => now.difference(failedAt) >= _identityLookupCooldown,
    );
    if (_failedIdentityLookups.containsKey(nostrPubKey)) {
      return Future.value(null);
    }

    final lookup = _lookUpPeerIdentity(nostrPubKey);
    _identityLookups[nostrPubKey] = lookup;
    return lookup.whenComplete(() {
      _identityLookups.remove(nostrPubKey);
    });
  }

  Future<VerifiedPeerIdentity?> _lookUpPeerIdentity(String nostrPubKey) async {
    _ensureActive();
    final selection = await _fetchVerifiedBundle(nostrPubKey);
    _ensureActive();
    // A session may have been set up while the lookup was running.
    final existing = await getVerifiedPeerIdentity(nostrPubKey);
    if (existing != null) return existing;
    if (selection == null) {
      _failedIdentityLookups[nostrPubKey] = DateTime.now();
      return null;
    }
    final (bundle, masterPubKeyHex) = selection;
    final identity = VerifiedPeerIdentity(
      nostrPubKeyHex: nostrPubKey,
      masterPubKeyHex: masterPubKeyHex,
      signalIdentityKeyBase64: bundle['identityPubKey'] as String,
      verifiedAt: DateTime.now(),
      sessionGeneration: sessionGeneration,
    );
    await signalStore.saveVerifiedPeerIdentity(identity);
    _ensureActive();
    return identity;
  }

  Future<bool> fetchAndEstablishSession(
    String recipientNostrPubKey, {
    String? masterPubKeyHex,
    bool force = false,
  }) async {
    _ensureActive();
    return withPeerLock(recipientNostrPubKey, () async {
      _ensureActive();
      if (!force) {
        final hasSession = await hasSignalSession(recipientNostrPubKey);
        if (hasSession) return true;
      }

      final selection = await _fetchVerifiedBundle(
        recipientNostrPubKey,
        masterPubKeyHex: masterPubKeyHex,
      );
      if (selection == null) return false;
      final (bundleMap, expectedMaster) = selection;
      AppLogger.debug(
        "PreKey bundle cryptographic binding verified successfully for ${AppLogger.redactNostrKey(recipientNostrPubKey)} (master: ${AppLogger.redactMasterKey(expectedMaster)})",
      );

      // Persist the cryptographically verified peer identity binding (G2, IB-01, IB-08)
      await signalStore.saveVerifiedPeerIdentity(
        VerifiedPeerIdentity(
          nostrPubKeyHex: recipientNostrPubKey,
          masterPubKeyHex: expectedMaster,
          signalIdentityKeyBase64: bundleMap['identityPubKey'] as String,
          verifiedAt: DateTime.now(),
          sessionGeneration: sessionGeneration,
        ),
      );
      _ensureActive();

      try {
        final registrationId = bundleMap['registrationId'];
        final identityPubKey = IdentityKey.fromBytes(
          base64Decode(bundleMap['identityPubKey']),
          0,
        );

        final signedPreKeyMap = bundleMap['signedPreKey'];
        final signedPreKeyId = signedPreKeyMap['id'];
        final signedPreKeyPub = Curve.decodePoint(
          base64Decode(signedPreKeyMap['pubKey']),
          0,
        );
        final signature = base64Decode(signedPreKeyMap['signature']);

        final rawOneTime = bundleMap['oneTimePreKeys'];
        int? preKeyId;
        ECPublicKey? preKeyPub;
        if (rawOneTime != null && rawOneTime is List && rawOneTime.isNotEmpty) {
          final oneTimePreKeys = List<Map<String, dynamic>>.from(rawOneTime);
          final randomIndex = dart_math.Random().nextInt(oneTimePreKeys.length);
          final randomOtkp = oneTimePreKeys[randomIndex];
          preKeyId = randomOtkp['id'] as int;
          preKeyPub = Curve.decodePoint(base64Decode(randomOtkp['pubKey']), 0);
        }

        final preKeyBundle = PreKeyBundle(
          registrationId,
          1,
          preKeyId,
          preKeyPub,
          signedPreKeyId,
          signedPreKeyPub,
          signature,
          identityPubKey,
        );

        final address = SignalProtocolAddress(recipientNostrPubKey, 1);
        final sessionBuilder = SessionBuilder(
          signalStore,
          signalStore,
          signalStore,
          signalStore,
          address,
        );

        _ensureActive();
        if (force) {
          // Only delete stale session once we have confirmed a new PreKeyBundle has been downloaded
          await signalStore.deleteSession(address);
          _ensureActive();
        }

        try {
          _ensureActive();
          await sessionBuilder.processPreKeyBundle(preKeyBundle);
          _ensureActive();
        } catch (e) {
          if (!isActive) {
            AppLogger.info(
              '[SECURITY] fetchAndEstablishSession aborted post-bundle: session generation $sessionGeneration is stale',
            );
            return false;
          }
          if (e is UntrustedIdentityException ||
              e.toString().contains('UntrustedIdentity')) {
            AppLogger.warning(
              "Untrusted Identity detected for ${AppLogger.redactNostrKey(recipientNostrPubKey)} during bundle processing. Blocking automatic session rebuild pending user confirmation...",
            );
            _pendingUntrustedIdentities[recipientNostrPubKey] = identityPubKey;
            _pendingPreKeyBundles[recipientNostrPubKey] = preKeyBundle;
            onIdentityKeyChanged?.call(recipientNostrPubKey);
            return false;
          } else {
            rethrow;
          }
        }
        _ensureActive();

        // Persist accepted prekey anti-rollback state (CRYPTO-PK-01)
        final candidateEpoch = bundleMap['bundleEpoch'] as int? ?? 0;
        final candidateTimestamp =
            bundleMap['issuedAt'] as int? ??
            bundleMap['timestamp'] as int? ??
            DateTime.now().millisecondsSinceEpoch;
        final candidateHash = MasterBindingVerifier.computeBundleHash(
          bundleMap,
        );
        await signalStore.savePeerPreKeyState(
          PeerPreKeyState(
            nostrPubKeyHex: recipientNostrPubKey,
            masterPubKeyHex: expectedMaster,
            lastBundleEpoch: candidateEpoch,
            lastBundleTimestamp: candidateTimestamp,
            lastBundleHash: candidateHash,
            updatedAt: DateTime.now(),
          ),
        );
        _ensureActive();

        AppLogger.info(
          "Successfully established Signal Session with ${AppLogger.redactNostrKey(recipientNostrPubKey)}",
        );
        return true;
      } catch (e) {
        AppLogger.error("Failed to process PreKey Bundle: $e");
        return false;
      }
    });
  }

  /// Encrypts an outgoing message once and advances the Signal sending chain ratchet.
  /// Returns a record of the generated (or supplied) [messageId] and the serializable payload map
  /// ready for atomic Outbox persistence or network transmission.
  Future<(String messageId, Map<String, dynamic> payloadMap)>
  prepareEncryptedPayload(
    String recipientNostrPubKey,
    String text, {
    DateTime? sentAt,
    String? messageId,
    String type = 'text',
    Map<String, dynamic>? extraBody,
    String? replyToId,
  }) async {
    _ensureActive();
    return withPeerLock(recipientNostrPubKey, () async {
      _ensureActive();
      if (isIdentityBlocked(recipientNostrPubKey)) {
        throw StateError(
          "Cannot encrypt payload for ${AppLogger.redactNostrKey(recipientNostrPubKey)}: peer's Signal identity key changed and is blocked pending verification.",
        );
      }
      try {
        AppLogger.debug(
          "Encrypting message for ${AppLogger.redactNostrKey(recipientNostrPubKey)}...",
        );
        final address = SignalProtocolAddress(recipientNostrPubKey, 1);
        final sessionCipher = SessionCipher(
          signalStore,
          signalStore,
          signalStore,
          signalStore,
          address,
        );

        final timestamp = sentAt ?? DateTime.now();
        final msgId = messageId ?? MndoMessageEnvelope.generateMessageId('msg');

        final bodyMap = <String, dynamic>{'text': text, ...?extraBody};

        final envelope = MndoMessageEnvelope(
          version: MndoMessageEnvelope.currentVersion,
          messageId: msgId,
          type: type,
          timestamp: timestamp.millisecondsSinceEpoch,
          senderMasterPubKey: masterPublicKeyHex,
          body: bodyMap,
          replyToId: replyToId,
        );

        final innerPayload = envelope.serialize();
        _ensureActive();
        final ciphertextMessage = await sessionCipher.encrypt(
          Uint8List.fromList(utf8.encode(innerPayload)),
        );
        _ensureActive();

        final payloadMap = <String, dynamic>{
          'type': ciphertextMessage.getType(),
          'ciphertext': base64Encode(ciphertextMessage.serialize()),
          'sentAt': timestamp.millisecondsSinceEpoch,
          'id': msgId,
        };

        return (msgId, payloadMap);
      } catch (e) {
        AppLogger.warning('Encryption failed: $e');
        rethrow;
      }
    });
  }

  /// Sends a previously prepared and encrypted payload map over the Nostr network.
  /// This operation does NOT advance the Signal ratchet and is completely idempotent.
  Future<void> sendPreparedPayload(
    String recipientNostrPubKey,
    Map<String, dynamic> payloadMap,
  ) async {
    _ensureActive();
    if (isIdentityBlocked(recipientNostrPubKey)) {
      throw StateError(
        "Cannot send payload to ${AppLogger.redactNostrKey(recipientNostrPubKey)}: peer's Signal identity key changed and is blocked pending verification.",
      );
    }
    try {
      final msgId = payloadMap['id'];
      final type = payloadMap['type'];
      AppLogger.debug(
        "Sending encrypted payload to relay (Type: $type, ID: $msgId)...",
      );
      _ensureActive();
      await nostrService.sendEncryptedPayload(
        recipientNostrPubKey,
        jsonEncode(payloadMap),
        sessionGen: sessionGeneration,
      );
      _ensureActive();
    } catch (e) {
      AppLogger.warning('Sending prepared payload failed: $e');
      rethrow;
    }
  }

  Future<String> sendMessage(
    String recipientNostrPubKey,
    String text, {
    DateTime? sentAt,
    String? messageId,
    String type = 'text',
    Map<String, dynamic>? extraBody,
    String? replyToId,
  }) async {
    _ensureActive();
    final (msgId, payloadMap) = await prepareEncryptedPayload(
      recipientNostrPubKey,
      text,
      sentAt: sentAt,
      messageId: messageId,
      type: type,
      extraBody: extraBody,
      replyToId: replyToId,
    );
    _ensureActive();
    await sendPreparedPayload(recipientNostrPubKey, payloadMap);
    return msgId;
  }

  Future<
    (
      String plaintext,
      String senderMasterPubKeyToVerify,
      DateTime? sentAt,
      String? messageId,
      bool isIdentityKeyChanged,
    )?
  >
  decryptMessage(String senderNostrPubKey, Map<String, dynamic> map) async {
    _ensureActive();
    return withPeerLock(senderNostrPubKey, () async {
      _ensureActive();
      try {
        final type = map['type'];
        final ciphertext = map['ciphertext'];

        final address = SignalProtocolAddress(senderNostrPubKey, 1);
        final sessionCipher = SessionCipher(
          signalStore,
          signalStore,
          signalStore,
          signalStore,
          address,
        );

        Uint8List plaintextBytes;
        bool isIdentityKeyChanged = false;
        if (type == CiphertextMessage.prekeyType) {
          final preKeyMessage = PreKeySignalMessage(base64Decode(ciphertext));
          try {
            plaintextBytes = await sessionCipher.decrypt(preKeyMessage);
            _ensureActive();
            // PreKey consumed during handshake; schedule debounced replenishment & updated Nostr bundle broadcast
            schedulePostConsumptionReplenishment();
          } catch (e) {
            if (e is DuplicateMessageException ||
                e.toString().contains('DuplicateMessage')) {
              AppLogger.info(
                '[RECV] Signal duplicate/replay prekey message for ${AppLogger.redactNostrKey(senderNostrPubKey)} (id: ${map['id']})',
              );
              return (
                '__DUPLICATE_MESSAGE__',
                '',
                null,
                map['id'] as String?,
                false,
              );
            }
            if (e is UntrustedIdentityException ||
                e.toString().contains('UntrustedIdentity')) {
              AppLogger.warning(
                "Peer identity key changed or reinstalled (UntrustedIdentity). Blocking message decryption pending user confirmation for ${AppLogger.redactNostrKey(senderNostrPubKey)}...",
              );
              _pendingUntrustedIdentities[senderNostrPubKey] =
                  preKeyMessage.identityKey;
              isIdentityKeyChanged = true;
              onIdentityKeyChanged?.call(senderNostrPubKey);
              return (
                '__UNTRUSTED_IDENTITY__',
                '',
                null,
                map['id'] as String?,
                true,
              );
            } else {
              rethrow;
            }
          }
        } else {
          final signalMessage = SignalMessage.fromSerialized(
            base64Decode(ciphertext),
          );
          try {
            plaintextBytes = await sessionCipher.decryptFromSignal(
              signalMessage,
            );
            _ensureActive();
          } catch (e) {
            if (e is DuplicateMessageException ||
                e.toString().contains('DuplicateMessage')) {
              AppLogger.info(
                '[RECV] Signal duplicate/replay message for ${AppLogger.redactNostrKey(senderNostrPubKey)} (id: ${map['id']})',
              );
              return (
                '__DUPLICATE_MESSAGE__',
                '',
                null,
                map['id'] as String?,
                false,
              );
            }
            if (e is NoSessionException ||
                e.toString().contains('NoSessionException') ||
                e is InvalidKeyIdException ||
                e.toString().contains('InvalidKeyIdException')) {
              AppLogger.warning(
                "Session desynchronized for ${AppLogger.redactNostrKey(senderNostrPubKey)} ($e). Requesting renegotiation...",
              );
              return (
                '__NEED_SESSION_RESET__',
                '',
                null,
                map['id'] as String?,
                false,
              );
            }
            rethrow;
          }
        }

        final rawDecrypted = utf8.decode(plaintextBytes);
        String text = rawDecrypted;
        DateTime? sentAt;
        String? senderMasterPubKey;
        String? messageId = map['id'] as String?;

        // Target #7: Parse formal MndoMessageEnvelope
        final envelope = MndoMessageEnvelope.tryParse(rawDecrypted);
        if (envelope != null) {
          messageId = envelope.messageId;
          senderMasterPubKey = envelope.senderMasterPubKey;
          sentAt = DateTime.fromMillisecondsSinceEpoch(envelope.timestamp);
          if (envelope.type == 'text') {
            text = envelope.body['text'] as String? ?? '';
          } else if (envelope.type == 'voice_note') {
            text =
                (envelope.body['text'] ?? envelope.body['payload'])
                    as String? ??
                rawDecrypted;
          } else if (envelope.type == 'receipt' || envelope.type == 'control') {
            text = rawDecrypted;
          } else {
            text = envelope.body['text'] as String? ?? rawDecrypted;
          }
        } else {
          // Fallback for legacy JSON
          try {
            final decoded = jsonDecode(rawDecrypted);
            if (decoded is Map<String, dynamic> &&
                decoded.containsKey('text')) {
              text = decoded['text'] as String? ?? rawDecrypted;
              if (decoded.containsKey('senderMasterPubKey')) {
                senderMasterPubKey = decoded['senderMasterPubKey'] as String?;
              }
              if (decoded.containsKey('sentAt')) {
                final rawSentAt = decoded['sentAt'];
                if (rawSentAt is int) {
                  sentAt = DateTime.fromMillisecondsSinceEpoch(rawSentAt);
                } else if (rawSentAt is String) {
                  sentAt = DateTime.tryParse(rawSentAt);
                }
              }
            }
          } catch (_) {
            // Plain text legacy message or control token like __SESSION_RESET__
          }
        }

        // Backward compatibility fallback to outer payload if older client sent it
        senderMasterPubKey ??= map['senderMasterPubKey'] as String? ?? '';

        // Fallback: check outer payload 'sentAt' if inner was not present
        if (sentAt == null && map.containsKey('sentAt')) {
          final rawSentAt = map['sentAt'];
          if (rawSentAt is int) {
            sentAt = DateTime.fromMillisecondsSinceEpoch(rawSentAt);
          } else if (rawSentAt is String) {
            sentAt = DateTime.tryParse(rawSentAt);
          }
        }

        return (
          text,
          senderMasterPubKey,
          sentAt,
          messageId,
          isIdentityKeyChanged,
        );
      } catch (e) {
        final msg = e.toString();
        final concise = msg.contains('No valid sessions')
            ? 'Session expired or uninitialized (No valid sessions)'
            : (msg.length > 100 ? '${msg.substring(0, 100)}...' : msg);
        AppLogger.warning(
          '[RECV] Signal decrypt error for ${AppLogger.redactNostrKey(senderNostrPubKey)} (id: ${map['id']}): $concise',
        );
        return null;
      }
    });
  }

  /// Explicit user gate: explicitly approve and trust a new identity key after user confirmation / safety number check.
  Future<bool> approveUntrustedIdentity(String peerNostrPubKey) async {
    _ensureActive();
    return withPeerLock(peerNostrPubKey, () async {
      _ensureActive();
      final address = SignalProtocolAddress(peerNostrPubKey, 1);
      final pendingKey = _pendingUntrustedIdentities[peerNostrPubKey];
      if (pendingKey != null) {
        _ensureActive();
        await signalStore.saveIdentity(address, pendingKey);
        _ensureActive();
        await signalStore.deleteSession(address);
        _ensureActive();
        _pendingUntrustedIdentities.remove(peerNostrPubKey);

        final pendingBundle = _pendingPreKeyBundles[peerNostrPubKey];
        if (pendingBundle != null) {
          try {
            final sessionBuilder = SessionBuilder(
              signalStore,
              signalStore,
              signalStore,
              signalStore,
              address,
            );
            _ensureActive();
            await sessionBuilder.processPreKeyBundle(pendingBundle);
            _ensureActive();
          } catch (e) {
            if (!isActive) return false;
            AppLogger.warning(
              '[SECURITY] Error processing approved PreKeyBundle: $e',
            );
          }
          _pendingPreKeyBundles.remove(peerNostrPubKey);
        }
        return isActive;
      }
      return false;
    });
  }

  /// Calculates the 60-digit safety number for comparing with a peer.
  ///
  /// Both sides must hash the same two identifiers, so each person is
  /// identified by their master key. Uses the new key while a key change is
  /// waiting for approval, and the trusted key otherwise.
  Future<String?> computeSafetyNumber(
    String peerNostrPubKey, {
    String? peerMasterPubKeyHex,
  }) async {
    try {
      _ensureActive();
      final verified = await getVerifiedPeerIdentity(peerNostrPubKey);
      final peerMaster = verified?.masterPubKeyHex ?? peerMasterPubKeyHex;
      if (peerMaster == null || peerMaster.isEmpty) return null;

      final remoteKey =
          _pendingUntrustedIdentities[peerNostrPubKey] ??
          await signalStore.getIdentity(
            SignalProtocolAddress(peerNostrPubKey, 1),
          );
      _ensureActive();
      if (remoteKey == null) return null;

      final fingerprint = NumericFingerprintGenerator(5200).createFor(
        0,
        utf8.encode(masterPublicKeyHex.toLowerCase()),
        signalStore.localIdentityKeyPair.getPublicKey(),
        utf8.encode(peerMaster.toLowerCase()),
        remoteKey,
      );
      return fingerprint.displayableFingerprint.getDisplayText();
    } catch (e) {
      AppLogger.warning('[SECURITY] Failed to compute safety number: $e');
      return null;
    }
  }

  /// Formats 60-digit raw safety number string into 12 readable blocks of 5 digits
  static String formatSafetyNumber(String rawDigits) {
    final clean = rawDigits.replaceAll(RegExp(r'\s+'), '');
    final chunks = <String>[];
    for (int i = 0; i < clean.length; i += 5) {
      chunks.add(clean.substring(i, dart_math.min(i + 5, clean.length)));
    }
    return chunks.join(' ');
  }
}
