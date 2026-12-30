import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';

import 'crypto_service.dart';

enum BindingRejectionReason {
  none,
  missingMasterKey,
  missingNostrKey,
  missingSignature,
  missingTimestamp,
  missingSignalIdentity,
  invalidSignatureFormat,
  signatureVerificationFailed,
  authorMismatch,
  masterKeyMismatch,
  timestampFutureSkew,
  timestampExpired,
  missingBundleEpoch,
  invalidBundleEpoch,
  staleBundleEpoch,
  conflictingBundleEpoch,
  invalidBundleVersion,
  missingRequiredV2Fields,
  invalidValidityInterval,
  duplicatePreKeyId,
}

class BindingVerificationResult {
  final bool isValid;
  final BindingRejectionReason reason;
  final String? errorMessage;
  final bool isStaleReplay;
  final String? bundleHash;

  const BindingVerificationResult.valid({
    this.isStaleReplay = false,
    this.bundleHash,
  }) : isValid = true,
       reason = BindingRejectionReason.none,
       errorMessage = null;

  const BindingVerificationResult.invalid(this.reason, this.errorMessage)
    : isValid = false,
      isStaleReplay = false,
      bundleHash = null;

  @override
  String toString() => isValid
      ? 'BindingVerificationResult(valid, isStaleReplay: $isStaleReplay, bundleHash: $bundleHash)'
      : 'BindingVerificationResult(invalid: $reason, error: $errorMessage)';
}

/// Centralized, authoritative verifier enforcing fail-closed cryptographic bindings
/// between Master Identity Keys (Ed25519), Nostr Transport Keys (secp256k1),
/// and Signal Encryption Keys (Curve25519).
class MasterBindingVerifier {
  final CryptoService cryptoService;

  MasterBindingVerifier({CryptoService? cryptoService})
    : cryptoService = cryptoService ?? CryptoService();

  /// Verifies a Kind 21111 presence ping event.
  /// Enforces mandatory presence of master key, nostr key, timestamp, and signature.
  /// Rejects future clock skew (>10m) and identifies stale replays (>80s).
  Future<BindingVerificationResult> verifyPresencePing({
    required String masterPubKeyHex,
    required String nostrPubKeyHex,
    required int? timestampMs,
    required String? signatureHex,
    DateTime? createdAt,
    required bool isOnline,
  }) async {
    if (masterPubKeyHex.isEmpty || masterPubKeyHex.length != 64) {
      return const BindingVerificationResult.invalid(
        BindingRejectionReason.missingMasterKey,
        'Master public key is missing or not 64 hex characters',
      );
    }

    if (nostrPubKeyHex.isEmpty) {
      return const BindingVerificationResult.invalid(
        BindingRejectionReason.missingNostrKey,
        'Nostr public key is missing or empty',
      );
    }

    if (signatureHex == null || signatureHex.isEmpty) {
      return const BindingVerificationResult.invalid(
        BindingRejectionReason.missingSignature,
        'Presence ping is missing masterSig delegation signature',
      );
    }

    if (signatureHex.length != 128) {
      return const BindingVerificationResult.invalid(
        BindingRejectionReason.invalidSignatureFormat,
        'masterSig delegation signature must be exactly 128 hex characters',
      );
    }

    if (timestampMs == null) {
      return const BindingVerificationResult.invalid(
        BindingRejectionReason.missingTimestamp,
        'Presence ping is missing timestamp',
      );
    }

    final now = DateTime.now();
    final nowMs = now.millisecondsSinceEpoch;
    final ageInSeconds = (nowMs - timestampMs) / 1000.0;

    // Drop pings with timestamps > 10 minutes in future
    if (ageInSeconds < -600) {
      return BindingVerificationResult.invalid(
        BindingRejectionReason.timestampFutureSkew,
        'Presence ping timestamp is > 10 minutes in the future (skew: ${ageInSeconds.toStringAsFixed(1)}s)',
      );
    }

    // Cryptographically verify delegation signature: MNDO-BIND:<nostrPubKey>:<timestamp>
    final isValidSig = await cryptoService.verifyDelegationToken(
      masterPubKeyHex: masterPubKeyHex,
      nostrPubKeyHex: nostrPubKeyHex,
      timestamp: timestampMs,
      signatureHex: signatureHex,
    );

    if (!isValidSig) {
      return const BindingVerificationResult.invalid(
        BindingRejectionReason.signatureVerificationFailed,
        'Cryptographic Ed25519 delegation signature verification failed',
      );
    }

    // Heartbeat TTL is ~70 seconds (sent every ~25s).
    // If an online ping was created > 80s ago, it's a stale event and must not revive a user as online.
    final isStaleReplay = isOnline && ageInSeconds > 80;

    return BindingVerificationResult.valid(isStaleReplay: isStaleReplay);
  }

  /// Computes a deterministic SHA-256 digest of a PreKey bundle's cryptographic contents,
  /// covering version, identity key, master binding signature, epoch, timestamps,
  /// registration ID, signed prekey (id, pubKey, sig), and sorted one-time prekeys.
  static String computeBundleHash(Map<String, dynamic> bundleMap) {
    final version = bundleMap['bundleVersion'] ?? '';
    final idPub = bundleMap['identityPubKey'] ?? '';
    final masterSig = bundleMap['masterBindingSig'] ?? '';
    final epoch = bundleMap['bundleEpoch'] ?? '';
    final issued = bundleMap['issuedAt'] ?? bundleMap['timestamp'] ?? '';
    final expires = bundleMap['expiresAt'] ?? '';
    final regId = bundleMap['registrationId'] ?? '';
    final signedPreKey = bundleMap['signedPreKey'];
    final spkId = signedPreKey is Map
        ? (signedPreKey['id'] ?? signedPreKey['keyId'] ?? '')
        : '';
    final spkPub = signedPreKey is Map ? (signedPreKey['pubKey'] ?? '') : '';
    final spkSig = signedPreKey is Map ? (signedPreKey['signature'] ?? '') : '';

    final rawOtks = bundleMap['oneTimePreKeys'];
    final sortedOtksStr = CryptoService.formatSortedOtks(
      rawOtks is List ? rawOtks : null,
    );

    final canonical =
        '$version|$idPub|$masterSig|$epoch|$issued|$expires|$regId|$spkId|$spkPub|$spkSig|$sortedOtksStr';
    return sha256.convert(utf8.encode(canonical)).toString();
  }

  /// Verifies a Kind 10446 Signal PreKey bundle before establishing a session.
  /// Enforces author matching, master key pinning, mandatory v3 protocol version,
  /// monotonic epoch (anti-rollback), semantic validity intervals, cryptographic Curve25519 SPK verification,
  /// and full Ed25519 bundle binding over all cryptographic components (FIX-01).
  Future<BindingVerificationResult> verifyPreKeyBundle({
    required String expectedMasterPubKeyHex,
    required String recipientNostrPubKey,
    required Map<String, dynamic> bundleMap,
    String? eventAuthor,
    int? storedEpoch,
    String? storedBundleHash,
    int? nowMs,
  }) async {
    if (expectedMasterPubKeyHex.isEmpty ||
        expectedMasterPubKeyHex.length != 64) {
      return const BindingVerificationResult.invalid(
        BindingRejectionReason.missingMasterKey,
        'Expected master public key is missing or not 64 hex characters',
      );
    }

    // Author check
    if (eventAuthor != null &&
        eventAuthor.isNotEmpty &&
        eventAuthor != recipientNostrPubKey) {
      return BindingVerificationResult.invalid(
        BindingRejectionReason.authorMismatch,
        'PreKey bundle event author ($eventAuthor) does not match expected recipient ($recipientNostrPubKey)',
      );
    }

    // Master key consistency check
    final bundleMaster = bundleMap['masterKey'] as String?;
    if (bundleMaster != null && bundleMaster != expectedMasterPubKeyHex) {
      return BindingVerificationResult.invalid(
        BindingRejectionReason.masterKeyMismatch,
        'PreKey bundle master key ($bundleMaster) does not match expected master ($expectedMasterPubKeyHex)',
      );
    }

    // Mandatory Protocol Version Check (v3 required, FIX-01)
    final bundleVersion = bundleMap['bundleVersion'];
    if (bundleVersion != 3) {
      return const BindingVerificationResult.invalid(
        BindingRejectionReason.invalidBundleVersion,
        'PreKey bundle bundleVersion must be 3',
      );
    }

    // Mandatory v3 Fields Check
    final masterBindingSig = bundleMap['masterBindingSig'] as String?;
    final identityPubBase64 = bundleMap['identityPubKey'] as String?;
    final issuedAt = bundleMap['issuedAt'] as int?;
    final expiresAt = bundleMap['expiresAt'] as int?;
    final bundleEpoch = bundleMap['bundleEpoch'] as int?;

    if (bundleEpoch == null || issuedAt == null || expiresAt == null) {
      return const BindingVerificationResult.invalid(
        BindingRejectionReason.missingRequiredV2Fields,
        'PreKey bundle is missing mandatory security fields (bundleEpoch, issuedAt, expiresAt)',
      );
    }

    if (masterBindingSig == null || masterBindingSig.isEmpty) {
      return const BindingVerificationResult.invalid(
        BindingRejectionReason.missingSignature,
        'PreKey bundle is missing required masterBindingSig',
      );
    }

    if (masterBindingSig.length != 128) {
      return const BindingVerificationResult.invalid(
        BindingRejectionReason.invalidSignatureFormat,
        'PreKey bundle masterBindingSig must be exactly 128 hex characters',
      );
    }

    if (identityPubBase64 == null || identityPubBase64.isEmpty) {
      return const BindingVerificationResult.invalid(
        BindingRejectionReason.missingSignalIdentity,
        'PreKey bundle is missing identityPubKey (Signal identity key)',
      );
    }

    // Epoch validity check (must be non-negative)
    if (bundleEpoch < 0) {
      return const BindingVerificationResult.invalid(
        BindingRejectionReason.invalidBundleEpoch,
        'PreKey bundle bundleEpoch must be a non-negative integer',
      );
    }

    // Semantic timestamp freshness & validity interval checks
    final current = nowMs ?? DateTime.now().millisecondsSinceEpoch;

    // Bounded future clock skew check (10 minutes)
    if (issuedAt > current + 600000) {
      return const BindingVerificationResult.invalid(
        BindingRejectionReason.timestampFutureSkew,
        'PreKey bundle issuedAt timestamp is in the future beyond allowed clock skew (10m)',
      );
    }

    // Validity interval consistency: expiresAt must be strictly greater than issuedAt
    if (expiresAt <= issuedAt) {
      return const BindingVerificationResult.invalid(
        BindingRejectionReason.invalidValidityInterval,
        'PreKey bundle expiresAt must be strictly greater than issuedAt',
      );
    }

    // Maximum allowed bundle lifetime: 30 days
    const maxBundleLifetimeMs = 30 * 24 * 60 * 60 * 1000;
    if (expiresAt - issuedAt > maxBundleLifetimeMs) {
      return const BindingVerificationResult.invalid(
        BindingRejectionReason.invalidValidityInterval,
        'PreKey bundle validity interval exceeds maximum allowed lifetime (30 days)',
      );
    }

    // Expiration check
    if (current > expiresAt) {
      return const BindingVerificationResult.invalid(
        BindingRejectionReason.timestampExpired,
        'PreKey bundle has expired (current time exceeds expiresAt)',
      );
    }

    // Registration ID validation: MANDATORY (must be positive integer in Signal range 1..16380)
    final regId = bundleMap['registrationId'];
    if (regId == null || regId is! int || regId <= 0 || regId > 16380) {
      return const BindingVerificationResult.invalid(
        BindingRejectionReason.missingRequiredV2Fields,
        'PreKey bundle registrationId is mandatory and must be an integer between 1 and 16380',
      );
    }

    // Signed PreKey structure validation: MANDATORY
    final signedPreKey = bundleMap['signedPreKey'];
    if (signedPreKey == null || signedPreKey is! Map) {
      return const BindingVerificationResult.invalid(
        BindingRejectionReason.missingRequiredV2Fields,
        'PreKey bundle signedPreKey structure is mandatory',
      );
    }
    final spkId = (signedPreKey['id'] ?? signedPreKey['keyId']) as int?;
    final spkPub = signedPreKey['pubKey'];
    final spkSig = signedPreKey['signature'];
    if (spkId == null || spkId < 0) {
      return const BindingVerificationResult.invalid(
        BindingRejectionReason.missingRequiredV2Fields,
        'PreKey bundle signedPreKey id must be a non-negative integer',
      );
    }
    if (spkPub is! String ||
        spkPub.isEmpty ||
        spkSig is! String ||
        spkSig.isEmpty) {
      return const BindingVerificationResult.invalid(
        BindingRejectionReason.missingRequiredV2Fields,
        'PreKey bundle signedPreKey must contain non-empty pubKey and signature',
      );
    }

    // Cryptographic validation of signedPreKey signature against identityPubKey using Curve25519 (FIX-01)
    try {
      final idBytes = base64Decode(identityPubBase64);
      final idKey = IdentityKey.fromBytes(idBytes, 0);
      final spkPubBytes = base64Decode(spkPub);
      final spkPoint = Curve.decodePoint(spkPubBytes, 0);
      final spkSigBytes = base64Decode(spkSig);
      final isSpkValid = Curve.verifySignature(
        idKey.publicKey,
        spkPoint.serialize(),
        spkSigBytes,
      );
      if (!isSpkValid) {
        return const BindingVerificationResult.invalid(
          BindingRejectionReason.signatureVerificationFailed,
          'SignedPreKey signature verification failed against identityPubKey',
        );
      }
    } catch (e) {
      return BindingVerificationResult.invalid(
        BindingRejectionReason.signatureVerificationFailed,
        'Failed to decode and verify SignedPreKey signature: $e',
      );
    }

    // One-Time PreKeys structure and duplicate ID validation
    // Signed and one-time prekeys have separate id ranges in Signal, so only
    // one-time ids are compared with each other.
    final seenPreKeyIds = <int>{};
    final rawOtks = bundleMap['oneTimePreKeys'];
    if (rawOtks != null) {
      if (rawOtks is! List) {
        return const BindingVerificationResult.invalid(
          BindingRejectionReason.missingRequiredV2Fields,
          'PreKey bundle oneTimePreKeys must be a list',
        );
      }
      for (final otk in rawOtks) {
        if (otk is! Map) {
          return const BindingVerificationResult.invalid(
            BindingRejectionReason.missingRequiredV2Fields,
            'PreKey bundle one-time prekey entry must be a map',
          );
        }
        final otkId = otk['id'] ?? otk['keyId'];
        final otkPub = otk['pubKey'];
        if (otkId == null || otkId is! int || otkId < 0) {
          return const BindingVerificationResult.invalid(
            BindingRejectionReason.missingRequiredV2Fields,
            'PreKey bundle one-time prekey must have a non-negative integer id',
          );
        }
        if (otkPub is! String || otkPub.isEmpty) {
          return const BindingVerificationResult.invalid(
            BindingRejectionReason.missingRequiredV2Fields,
            'PreKey bundle one-time prekey must have a non-empty pubKey',
          );
        }
        if (seenPreKeyIds.contains(otkId)) {
          return BindingVerificationResult.invalid(
            BindingRejectionReason.duplicatePreKeyId,
            'PreKey bundle contains duplicate prekey ID ($otkId)',
          );
        }
        seenPreKeyIds.add(otkId);
      }
    }

    final sortedOtksStr = CryptoService.formatSortedOtks(
      rawOtks is List ? rawOtks : null,
    );

    // Cryptographic verification of v3 token over complete bundle object (FIX-01)
    final isValid = await cryptoService.verifyBundleBindingTokenV3(
      masterPubKeyHex: expectedMasterPubKeyHex,
      nostrPubKeyHex: recipientNostrPubKey,
      signalIdentityPubBase64: identityPubBase64,
      registrationId: regId,
      bundleEpoch: bundleEpoch,
      issuedAt: issuedAt,
      expiresAt: expiresAt,
      signedPreKeyId: spkId,
      signedPreKeyPubBase64: spkPub,
      signedPreKeySigBase64: spkSig,
      sortedOtksStr: sortedOtksStr,
      version: 3,
      signatureHex: masterBindingSig,
    );

    if (!isValid) {
      return const BindingVerificationResult.invalid(
        BindingRejectionReason.signatureVerificationFailed,
        'Cryptographic Ed25519 bundle binding signature verification failed',
      );
    }

    final candidateHash = computeBundleHash(bundleMap);

    // Anti-rollback / monotonic epoch verification against persisted state (evaluated only after cryptographic signature verification!)
    if (storedEpoch != null) {
      if (bundleEpoch < storedEpoch) {
        return BindingVerificationResult.invalid(
          BindingRejectionReason.staleBundleEpoch,
          'Candidate PreKey bundle epoch ($bundleEpoch) is older than accepted epoch ($storedEpoch)',
        );
      } else if (bundleEpoch == storedEpoch) {
        if (storedBundleHash != null &&
            storedBundleHash.isNotEmpty &&
            candidateHash != storedBundleHash) {
          return BindingVerificationResult.invalid(
            BindingRejectionReason.conflictingBundleEpoch,
            'Candidate PreKey bundle conflicts with already accepted bundle for epoch $bundleEpoch',
          );
        }
      }
    }

    return BindingVerificationResult.valid(bundleHash: candidateHash);
  }

  /// Verifies a control message (e.g. RESET_SESSION).
  /// Strictly requires a valid signature and timestamp; no unsigned fallback allowed.
  Future<BindingVerificationResult> verifyControlMessage({
    required String? senderMasterPubKeyHex,
    required String controlType,
    required String recipientNostrPubKey,
    required int? timestampMs,
    required String? signatureHex,
  }) async {
    if (senderMasterPubKeyHex == null ||
        senderMasterPubKeyHex.isEmpty ||
        senderMasterPubKeyHex.length != 64) {
      return const BindingVerificationResult.invalid(
        BindingRejectionReason.missingMasterKey,
        'Control message sender master key is missing or invalid',
      );
    }

    if (signatureHex == null || signatureHex.isEmpty) {
      return const BindingVerificationResult.invalid(
        BindingRejectionReason.missingSignature,
        'Control message is missing required cryptographic signature',
      );
    }

    if (signatureHex.length != 128) {
      return const BindingVerificationResult.invalid(
        BindingRejectionReason.invalidSignatureFormat,
        'Control message signature must be 128 hex characters',
      );
    }

    if (timestampMs == null) {
      return const BindingVerificationResult.invalid(
        BindingRejectionReason.missingTimestamp,
        'Control message is missing timestamp',
      );
    }

    final isValid = await cryptoService.verifyControlToken(
      masterPubKeyHex: senderMasterPubKeyHex,
      control: controlType,
      recipientNostrPubKey: recipientNostrPubKey,
      timestamp: timestampMs,
      signatureHex: signatureHex,
    );

    if (!isValid) {
      return const BindingVerificationResult.invalid(
        BindingRejectionReason.signatureVerificationFailed,
        'Control message Ed25519 signature verification failed',
      );
    }

    return const BindingVerificationResult.valid();
  }

  /// Verifies that a profile metadata event (Kind 0) originates from the
  /// user's verified Nostr routing public key.
  BindingVerificationResult verifyProfileMetadataAuthor({
    required String masterPubKeyHex,
    required String eventAuthorNostrPubKey,
    required String pinnedNostrPubKey,
  }) {
    if (eventAuthorNostrPubKey != pinnedNostrPubKey) {
      return BindingVerificationResult.invalid(
        BindingRejectionReason.authorMismatch,
        'Kind 0 profile author ($eventAuthorNostrPubKey) does not match verified Nostr key ($pinnedNostrPubKey)',
      );
    }

    return const BindingVerificationResult.valid();
  }
}
