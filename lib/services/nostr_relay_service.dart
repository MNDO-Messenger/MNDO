import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:dart_nostr/dart_nostr.dart';
import 'package:crypto/crypto.dart';
import 'package:connectivity_plus/connectivity_plus.dart';

import 'account_session.dart';
import 'app_logger.dart';
import 'nostr_event_verifier.dart';

enum NostrConnectionState {
  disconnected,
  connecting,
  connected,
  resubscribing,
  ready,
  failed,
}

class NostrRelayService {
  NostrRelayService._internal();
  static final NostrRelayService _instance = NostrRelayService._internal();
  factory NostrRelayService() => _instance;

  NostrKeyPairs? _nostrKeyPair;
  int? _activeSessionGeneration;
  // Fail-closed default (BUG 6): presence is suppressed until user privacy settings are loaded and applied
  bool _isPresenceSuppressed = true;

  int? get activeSessionGeneration => _activeSessionGeneration;
  bool get isPresenceSuppressed => _isPresenceSuppressed;

  /// Sets the authoritative presence privacy boundary (BUG 3).
  /// When suppressed (hidden mode), zero presence pings or public profile broadcasts will reach relays.
  void setPresenceSuppressed(bool suppressed) {
    _isPresenceSuppressed = suppressed;
    AppLogger.info(
      '[NOSTR] Authoritative privacy boundary updated: presenceSuppressed=$_isPresenceSuppressed',
    );
  }

  @visibleForTesting
  Future<void> Function()? transportDisconnectOverride;

  void _ensureActive([int? sessionGen]) {
    if (_nostrKeyPair == null) {
      throw StateError(
        'NostrRelayService operation rejected: transport has no active keys',
      );
    }
    if (_activeSessionGeneration == null ||
        !AccountSession.isGenerationValid(_activeSessionGeneration!)) {
      throw StateError(
        'NostrRelayService operation rejected: active transport session generation $_activeSessionGeneration is stale or uninitialized (active: ${AccountSession.currentGeneration})',
      );
    }
    if (sessionGen != null) {
      if (!AccountSession.isGenerationValid(sessionGen)) {
        throw StateError(
          'NostrRelayService operation rejected: caller session generation $sessionGen is stale (active: ${AccountSession.currentGeneration})',
        );
      }
      if (_activeSessionGeneration != sessionGen) {
        throw StateError(
          'NostrRelayService operation rejected: caller generation $sessionGen does not match transport generation $_activeSessionGeneration',
        );
      }
    }
  }

  /// Derive a Nostr secp256k1 keypair from the mnemonic seed.
  void initKeys(String mnemonicSeedHex, {int? sessionGeneration}) {
    // Hash the seed to get a deterministic 32-byte private key for Nostr
    final hash = sha256.convert(utf8.encode('${mnemonicSeedHex}_nostr')).bytes;
    final privateKeyHex = hash
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join('');

    _nostrKeyPair = NostrKeyPairs(private: privateKeyHex);
    _activeSessionGeneration =
        sessionGeneration ?? AccountSession.currentGeneration;
    // Logging out stops the watchdog, so start it again for the new account
    if (_isWatchdogEnabled) _startWatchdog();
  }

  String get publicHex => _nostrKeyPair?.public ?? '';
  bool get hasKeys => _nostrKeyPair != null;

  /// Creates a BUD-11 signed authorization header for Blossom blob management.
  /// Throws [StateError] if keys or session generation are inactive or stale.
  String createBlossomAuthHeader({
    required String sha256Hex,
    required String action,
    int validSeconds = 300,
    required int sessionGen,
  }) {
    _ensureActive(sessionGen);
    final exp = (DateTime.now().millisecondsSinceEpoch ~/ 1000) + validSeconds;
    final event = NostrEvent.fromPartialData(
      kind: 24242,
      tags: [
        ['t', action],
        ['x', sha256Hex],
        ['expiration', exp.toString()],
      ],
      content: 'Authorize $action $sha256Hex',
      keyPairs: _nostrKeyPair!,
    );
    final eventMap = event.toMap();
    final jsonStr = jsonEncode(eventMap);
    final base64Auth = base64Encode(utf8.encode(jsonStr));
    return 'Nostr $base64Auth';
  }

  // --- Connection State Machine & Lifecycle ---
  NostrConnectionState _state = NostrConnectionState.disconnected;
  NostrConnectionState get state => _state;
  bool get isReady => _state == NostrConnectionState.ready;
  bool get isConnected =>
      _state == NostrConnectionState.connected ||
      _state == NostrConnectionState.resubscribing ||
      _state == NostrConnectionState.ready;

  final List<void Function()> _onReadyCallbacks = [];

  void addOnReadyListener(void Function() callback) {
    if (!_onReadyCallbacks.contains(callback)) {
      _onReadyCallbacks.add(callback);
    }
    if (isReady) {
      try {
        callback();
      } catch (e) {
        AppLogger.warning(
          '[NOSTR] Error executing immediate ready listener: $e',
        );
      }
    }
  }

  void removeOnReadyListener(void Function() callback) {
    _onReadyCallbacks.remove(callback);
  }

  void _notifyReady() {
    for (final cb in List<void Function()>.of(_onReadyCallbacks)) {
      try {
        cb();
      } catch (e) {
        AppLogger.warning('[NOSTR] Error executing ready listener: $e');
      }
    }
  }

  int _connectionGeneration = 0;
  int get connectionGeneration => _connectionGeneration;

  Future<void>? _reconnectFuture;

  // --- Subscription Registry ---
  void Function(NostrEvent event)? _messageHandler;
  DateTime Function()? _messageSinceProvider;
  String? _activeMessageSubscriptionId;
  StreamSubscription<NostrEvent>? _activeMessageStreamSub;

  void Function(NostrEvent event)? _presenceHandler;
  String? _activePresenceSubscriptionId;
  StreamSubscription<NostrEvent>? _activePresenceStreamSub;

  /// Register application-level Kind 4444 message subscription handler
  void registerMessageSubscription({
    required void Function(NostrEvent event) onEvent,
    DateTime Function()? sinceProvider,
  }) {
    _messageHandler = onEvent;
    _messageSinceProvider = sinceProvider;
    if (isConnected) {
      _subscribeMessagesInternal().then((ok) {
        if (ok && _state != NostrConnectionState.ready) {
          _state = NostrConnectionState.ready;
          AppLogger.info(
            '[NOSTR #$_connectionGeneration] READY (registered message subscription active)',
          );
        }
      });
    }
  }

  /// Unregister message subscription
  void unregisterMessageSubscription() {
    _messageHandler = null;
    _messageSinceProvider = null;
    _cancelMessageSubscription();
  }

  /// Register application-level Kind 0 & Kind 21111 profile/presence subscription handler
  void registerPresenceSubscription({
    required void Function(NostrEvent event) onEvent,
  }) {
    _presenceHandler = onEvent;
    if (isConnected) {
      _subscribePresenceInternal();
    }
  }

  /// Unregister presence subscription
  void unregisterPresenceSubscription() {
    _presenceHandler = null;
    _cancelPresenceSubscription();
  }

  void _cancelMessageSubscription() {
    if (_activeMessageStreamSub != null) {
      _activeMessageStreamSub!.cancel();
      _activeMessageStreamSub = null;
    }
    if (_activeMessageSubscriptionId != null) {
      try {
        Nostr.instance.subscriptions.closeSubscription(
          _activeMessageSubscriptionId!,
        );
      } catch (_) {}
      _activeMessageSubscriptionId = null;
    }
  }

  void _cancelPresenceSubscription() {
    if (_activePresenceStreamSub != null) {
      _activePresenceStreamSub!.cancel();
      _activePresenceStreamSub = null;
    }
    if (_activePresenceSubscriptionId != null) {
      try {
        Nostr.instance.subscriptions.closeSubscription(
          _activePresenceSubscriptionId!,
        );
      } catch (_) {}
      _activePresenceSubscriptionId = null;
    }
  }

  Timer? _retryTimer;
  Timer? _watchdogTimer;
  bool _isWatchdogEnabled = false;

  @visibleForTesting
  bool get isWatchdogRunning => _watchdogTimer?.isActive ?? false;

  DateTime? _lastRelayActivity;
  DateTime? get lastRelayActivity => _lastRelayActivity;

  int _reconnectAttempt = 0;
  int get reconnectAttempt => _reconnectAttempt;

  Duration _calculateBackoff(int attempt) {
    // 1s, 2s, 4s, 8s, 16s, up to max 30s
    final seconds = min(30, 1 << min(attempt, 5));
    // Add ±250ms random jitter to avoid thundering herd on relays
    final jitterMs = Random().nextInt(500);
    return Duration(milliseconds: (seconds * 1000) + jitterMs);
  }

  void _scheduleReconnectRetry({bool immediate = false}) {
    final sessionGen = _activeSessionGeneration;
    if (sessionGen == null || !AccountSession.isGenerationValid(sessionGen)) {
      return;
    }
    _retryTimer?.cancel();
    if (immediate) {
      _retryTimer = Timer(Duration.zero, () {
        if (_activeSessionGeneration != sessionGen ||
            !AccountSession.isGenerationValid(sessionGen)) {
          return;
        }
        if (_state != NostrConnectionState.ready) {
          connectToRelays(force: true);
        }
      });
      return;
    }

    _reconnectAttempt++;
    final delay = _calculateBackoff(_reconnectAttempt);
    AppLogger.debug(
      '[NOSTR #$_connectionGeneration] Scheduling reconnect attempt #$_reconnectAttempt in ${delay.inMilliseconds}ms (sessionGen: $sessionGen)...',
    );
    _retryTimer = Timer(delay, () {
      if (_activeSessionGeneration != sessionGen ||
          !AccountSession.isGenerationValid(sessionGen)) {
        return;
      }
      if (_state != NostrConnectionState.ready) {
        AppLogger.debug(
          '[NOSTR #$_connectionGeneration] Executing scheduled reconnect attempt #$_reconnectAttempt (sessionGen: $sessionGen)...',
        );
        connectToRelays(force: true);
      }
    });
  }

  /// Centralized recovery pipeline: marks transport as unhealthy, safely tears down stale
  /// connection-scoped subscriptions asynchronously, and starts the serialized reconnect loop.
  void _markTransportUnhealthy(String reason) {
    if (_state == NostrConnectionState.disconnected ||
        _state == NostrConnectionState.connecting) {
      return;
    }
    AppLogger.warning(
      '[NOSTR #$_connectionGeneration] Transport UNHEALTHY ($reason). Initiating recovery pipeline...',
    );
    _state = NostrConnectionState.disconnected;

    // Safely tear down active subscription streams asynchronously to avoid onDone/onError callback recursion
    _safeTeardownSubscriptions();

    // Trigger serialized reconnect with exponential backoff
    _scheduleReconnectRetry();
  }

  void markTransportUnhealthyForTest(String reason) =>
      _markTransportUnhealthy(reason);

  void _safeTeardownSubscriptions() {
    final msgSub = _activeMessageStreamSub;
    _activeMessageStreamSub = null;
    final msgId = _activeMessageSubscriptionId;
    _activeMessageSubscriptionId = null;

    final presenceSub = _activePresenceStreamSub;
    _activePresenceStreamSub = null;
    final presenceId = _activePresenceSubscriptionId;
    _activePresenceSubscriptionId = null;

    Future.microtask(() async {
      try {
        await msgSub?.cancel();
      } catch (_) {}
      try {
        if (msgId != null) {
          Nostr.instance.subscriptions.closeSubscription(msgId);
        }
      } catch (_) {}
      try {
        await presenceSub?.cancel();
      } catch (_) {}
      try {
        if (presenceId != null) {
          Nostr.instance.subscriptions.closeSubscription(presenceId);
        }
      } catch (_) {}
    });
  }

  /// Fully tears down the current account session within NostrRelayService:
  /// - Cancels watchdog and reconnect retry timers
  /// - Closes and cancels message and presence subscriptions
  /// - Clears registered message/presence handlers
  /// - Clears all ready listeners
  /// - Wipes _nostrKeyPair to null
  /// - Resets reconnect counters and in-flight connection futures
  /// - Sets state to disconnected
  /// - Disconnects the underlying WebSocket transport
  Future<void> teardownSession([int? sessionGen]) async {
    if (sessionGen != null &&
        _activeSessionGeneration != null &&
        _activeSessionGeneration != sessionGen) {
      AppLogger.info(
        '[NOSTR] Rejecting stale teardownSession for gen $sessionGen (active transport generation is $_activeSessionGeneration)',
      );
      return;
    }
    AppLogger.info(
      '[NOSTR] Tearing down Nostr session (sessionGen: $sessionGen)...',
    );
    _watchdogTimer?.cancel();
    _watchdogTimer = null;
    _retryTimer?.cancel();
    _retryTimer = null;
    _cancelMessageSubscription();
    _cancelPresenceSubscription();
    _onReadyCallbacks.clear();
    _messageHandler = null;
    _presenceHandler = null;
    _messageSinceProvider = null;
    _nostrKeyPair = null;
    _activeSessionGeneration = null;
    _reconnectAttempt = 0;
    _reconnectFuture = null;
    _state = NostrConnectionState.disconnected;
    // Propagate transport disconnect failure so AccountSession captures it
    if (transportDisconnectOverride != null) {
      await transportDisconnectOverride!();
    } else {
      await Nostr.instance.disconnect();
    }
  }

  /// Cleanly closes all application subscriptions
  void disposeSubscriptions() {
    _isWatchdogEnabled = false;
    _watchdogTimer?.cancel();
    _watchdogTimer = null;
    _retryTimer?.cancel();
    _retryTimer = null;
    _cancelMessageSubscription();
    _cancelPresenceSubscription();
  }

  Future<bool> _subscribeMessagesInternal({int? sessionGen}) async {
    final gen = sessionGen ?? _activeSessionGeneration;
    if (gen == null ||
        !AccountSession.isGenerationValid(gen) ||
        _activeSessionGeneration != gen) {
      return false;
    }
    _cancelMessageSubscription();
    if (_messageHandler == null) return true;
    if (_nostrKeyPair == null) {
      AppLogger.warning(
        '[NOSTR #$_connectionGeneration] Cannot subscribe messages: keypair not initialized',
      );
      return false;
    }

    final since = _messageSinceProvider != null
        ? _messageSinceProvider!()
        : DateTime.now().subtract(const Duration(days: 30));

    final request = NostrRequest(
      filters: [
        NostrFilter(kinds: [4444], p: [_nostrKeyPair!.public], since: since),
      ],
    );

    final subResult = Nostr.instance.subscribeRequest(request);
    return subResult.fold(
      (subscription) {
        _activeMessageSubscriptionId = subscription.subscriptionId;
        final verifiedMessages = NostrEventVerificationQueue((event) {
          if (_activeSessionGeneration != gen ||
              !AccountSession.isGenerationValid(gen)) {
            return;
          }
          _messageHandler?.call(event);
        });
        _activeMessageStreamSub = subscription.stream.listen(
          (event) {
            if (_activeSessionGeneration != gen ||
                !AccountSession.isGenerationValid(gen)) {
              AppLogger.debug(
                '[NOSTR] Message stream ignored: stale session gen $gen != current ${AccountSession.currentGeneration}',
              );
              return;
            }
            _lastRelayActivity = DateTime.now();
            verifiedMessages.add(event);
          },
          onError: (err) {
            if (_activeSessionGeneration != gen ||
                !AccountSession.isGenerationValid(gen)) {
              return;
            }
            AppLogger.warning(
              '[NOSTR #$_connectionGeneration] Message stream error: $err',
            );
            _markTransportUnhealthy('message_stream_error: $err');
          },
          onDone: () {
            if (_activeSessionGeneration != gen ||
                !AccountSession.isGenerationValid(gen)) {
              return;
            }
            AppLogger.warning(
              '[NOSTR #$_connectionGeneration] Message subscription stream CLOSED by relay.',
            );
            _markTransportUnhealthy('message_stream_closed');
          },
        );
        AppLogger.debug(
          '[NOSTR #$_connectionGeneration] SUBSCRIBED messages (id: ${subscription.subscriptionId}, since: $since, sessionGen: $gen)',
        );
        return true;
      },
      (failure) {
        AppLogger.warning(
          '[NOSTR #$_connectionGeneration] Failed subscribing messages: ${failure.message}',
        );
        return false;
      },
    );
  }

  Future<bool> _subscribePresenceInternal({int? sessionGen}) async {
    final gen = sessionGen ?? _activeSessionGeneration;
    if (gen == null ||
        !AccountSession.isGenerationValid(gen) ||
        _activeSessionGeneration != gen) {
      return false;
    }
    _cancelPresenceSubscription();
    if (_presenceHandler == null) return true;

    final request = NostrRequest(
      filters: [
        NostrFilter(
          kinds: [0],
          since: DateTime.now().subtract(const Duration(days: 7)),
          limit: 150,
        ),
        NostrFilter(
          kinds: [21111],
          since: DateTime.now().subtract(const Duration(minutes: 30)), // 30-minute window to tolerate cross-device clock skew; stale heartbeats are filtered locally
        ),
      ],
    );

    final subResult = Nostr.instance.subscribeRequest(request);
    return subResult.fold(
      (subscription) {
        _activePresenceSubscriptionId = subscription.subscriptionId;
        final verifiedPresence = NostrEventVerificationQueue((event) {
          if (_activeSessionGeneration != gen ||
              !AccountSession.isGenerationValid(gen)) {
            return;
          }
          _presenceHandler?.call(event);
        });
        _activePresenceStreamSub = subscription.stream.listen(
          (event) {
            if (_activeSessionGeneration != gen ||
                !AccountSession.isGenerationValid(gen)) {
              AppLogger.debug(
                '[NOSTR] Presence stream ignored: stale session gen $gen != current ${AccountSession.currentGeneration}',
              );
              return;
            }
            _lastRelayActivity = DateTime.now();
            verifiedPresence.add(event);
          },
          onError: (err) {
            if (_activeSessionGeneration != gen ||
                !AccountSession.isGenerationValid(gen)) {
              return;
            }
            AppLogger.warning(
              '[NOSTR #$_connectionGeneration] Presence stream error: $err',
            );
            _markTransportUnhealthy('presence_stream_error: $err');
          },
          onDone: () {
            if (_activeSessionGeneration != gen ||
                !AccountSession.isGenerationValid(gen)) {
              return;
            }
            AppLogger.warning(
              '[NOSTR #$_connectionGeneration] Presence stream CLOSED by relay.',
            );
            _markTransportUnhealthy('presence_stream_closed');
          },
        );
        AppLogger.debug(
          '[NOSTR #$_connectionGeneration] SUBSCRIBED presence (id: ${subscription.subscriptionId}, sessionGen: $gen)',
        );
        return true;
      },
      (failure) {
        AppLogger.warning(
          '[NOSTR #$_connectionGeneration] Failed subscribing presence: ${failure.message}',
        );
        return false;
      },
    );
  }

  /// Recreates all registered subscriptions on the active WebSocket connection
  Future<bool> resubscribeAll({int? sessionGen}) async {
    final gen = sessionGen ?? _activeSessionGeneration;
    if (gen == null ||
        !AccountSession.isGenerationValid(gen) ||
        _activeSessionGeneration != gen) {
      AppLogger.debug(
        '[NOSTR #$_connectionGeneration] resubscribeAll aborted: invalid or stale session $gen',
      );
      return false;
    }
    AppLogger.debug(
      '[NOSTR #$_connectionGeneration] RESUBSCRIBING application streams (sessionGen: $gen)...',
    );
    _state = NostrConnectionState.resubscribing;
    final msgOk = await _subscribeMessagesInternal(sessionGen: gen);
    if (_activeSessionGeneration != gen ||
        !AccountSession.isGenerationValid(gen)) {
      return false;
    }
    final presenceOk = await _subscribePresenceInternal(sessionGen: gen);
    if (_activeSessionGeneration != gen ||
        !AccountSession.isGenerationValid(gen)) {
      return false;
    }
    return msgOk && presenceOk;
  }

  /// Initialize or recover Relay connections with strict mutex serialization
  Future<void> connectToRelays({bool force = false}) {
    final sessionGen = _activeSessionGeneration;
    if (sessionGen == null || !AccountSession.isGenerationValid(sessionGen)) {
      return Future.value();
    }
    if (isReady && Nostr.instance.isConnected && !force) return Future.value();
    if (_reconnectFuture != null) return _reconnectFuture!;
    _reconnectFuture = _doConnect(force: force);
    return _reconnectFuture!.whenComplete(() {
      _reconnectFuture = null;
    });
  }

  Future<void> _doConnect({bool force = false}) async {
    final sessionGen = _activeSessionGeneration;
    if (sessionGen == null || !AccountSession.isGenerationValid(sessionGen)) {
      _state = NostrConnectionState.disconnected;
      return;
    }
    _connectionGeneration++;
    final currentGen = _connectionGeneration;
    _state = NostrConnectionState.connecting;
    AppLogger.debug(
      '[NOSTR #$currentGen] CONNECTING (force: $force, attempt: $_reconnectAttempt, sessionGen: $sessionGen)...',
    );

    try {
      if (force) {
        AppLogger.debug(
          '[NOSTR #$currentGen] DISCONNECTING broken/stale socket...',
        );
        _cancelMessageSubscription();
        _cancelPresenceSubscription();
        try {
          await Nostr.instance.disconnect();
        } catch (_) {}
      }

      if (_activeSessionGeneration != sessionGen ||
          !AccountSession.isGenerationValid(sessionGen)) {
        AppLogger.debug(
          '[NOSTR #$currentGen] Connect aborted: session generation changed during disconnect',
        );
        return;
      }

      final connectResult = await Nostr.instance.connect([
        'wss://relay.damus.io',
        'wss://nos.lol',
        'wss://relay.snort.social',
      ]);

      if (_activeSessionGeneration != sessionGen ||
          !AccountSession.isGenerationValid(sessionGen)) {
        AppLogger.debug(
          '[NOSTR #$currentGen] Connect aborted: session generation changed during Nostr.connect',
        );
        return;
      }

      if (connectResult.isFailure) {
        AppLogger.warning(
          '[NOSTR #$currentGen] Relay connection failed: ${connectResult.failureOrNull}',
        );
        _state = NostrConnectionState.failed;
        _scheduleReconnectRetry();
      } else {
        AppLogger.info('[NOSTR #$currentGen] CONNECTED to Nostr relays.');
        _state = NostrConnectionState.connected;
        final subscriptionsOk = await resubscribeAll(sessionGen: sessionGen);
        if (_activeSessionGeneration != sessionGen ||
            !AccountSession.isGenerationValid(sessionGen)) {
          AppLogger.debug(
            '[NOSTR #$currentGen] Connect aborted: session generation changed during resubscribeAll',
          );
          return;
        }
        if (subscriptionsOk) {
          _state = NostrConnectionState.ready;
          _reconnectAttempt =
              0; // Reset backoff counter on full successful recovery!
          _lastRelayActivity = DateTime.now();
          AppLogger.info(
            '[NOSTR #$currentGen] READY (transport + all subscriptions active)',
          );
          _notifyReady();
        } else {
          AppLogger.warning(
            '[NOSTR #$currentGen] Subscription failed — entering failed state to schedule retry',
          );
          _state = NostrConnectionState.failed;
          _scheduleReconnectRetry();
        }
      }
    } catch (e) {
      if (_activeSessionGeneration != sessionGen ||
          !AccountSession.isGenerationValid(sessionGen)) {
        AppLogger.debug(
          '[NOSTR #$currentGen] Connect aborted in catch: session generation changed',
        );
        return;
      }
      AppLogger.error(
        '[NOSTR #$currentGen] Exception during relay connection: $e',
      );
      _state = NostrConnectionState.failed;
      _scheduleReconnectRetry();
    }
  }

  /// Start OS-level network listeners and watchdog heartbeat
  void initConnectionListeners() {
    Connectivity().onConnectivityChanged.listen((
      List<ConnectivityResult> results,
    ) {
      if (!results.contains(ConnectivityResult.none)) {
        AppLogger.info(
          '[NOSTR] Network restored via ConnectivityPlus. Resetting backoff and triggering reconnect...',
        );
        _reconnectAttempt = 0;
        _retryTimer?.cancel();
        connectToRelays(force: true);
      }
    });

    enableWatchdog();
  }

  /// Keeps checking the connection for this account and any later one.
  void enableWatchdog() {
    _isWatchdogEnabled = true;
    _startWatchdog();
  }

  void _startWatchdog() {
    _watchdogTimer?.cancel();
    _watchdogTimer = Timer.periodic(const Duration(seconds: 25), (_) {
      final sessionGen = AccountSession.currentGeneration;
      if (!AccountSession.isGenerationValid(sessionGen)) {
        _watchdogTimer?.cancel();
        _watchdogTimer = null;
        return;
      }
      if (_state == NostrConnectionState.ready) {
        final isClientConnected = Nostr.instance.isConnected;
        final hasMessageSub =
            _messageHandler == null ||
            (_activeMessageStreamSub != null &&
                _activeMessageSubscriptionId != null);
        if (!isClientConnected || !hasMessageSub) {
          _markTransportUnhealthy(
            'watchdog_detected_dead_connection(connected=$isClientConnected, sub=$hasMessageSub)',
          );
        }
      } else if (_state == NostrConnectionState.failed ||
          _state == NostrConnectionState.disconnected) {
        AppLogger.debug(
          '[NOSTR #$_connectionGeneration] Watchdog fallback for disconnected/failed state...',
        );
        _scheduleReconnectRetry();
      }
    });
  }

  /// Send our custom encrypted payload as a Regular Nostr Event (Kind 4444)
  Future<void> sendEncryptedPayload(
    String recipientNostrPubkey,
    String base64Payload, {
    required int sessionGen,
  }) async {
    _ensureActive(sessionGen);
    final event = NostrEvent.fromPartialData(
      kind: 4444,
      content: base64Payload,
      keyPairs: _nostrKeyPair!,
      tags: [
        ['p', recipientNostrPubkey], // Tag the recipient so they can filter it
      ],
    );

    _ensureActive(sessionGen);
    AppLogger.debug(
      '[NOSTR] PUBLISH message to ${AppLogger.redactNostrKey(recipientNostrPubkey)} (sessionGen: $sessionGen)',
    );
    try {
      final publishResult = await Nostr.instance
          .publish(event)
          .timeout(const Duration(seconds: 10));
      if (!AccountSession.isGenerationValid(sessionGen)) {
        AppLogger.warning(
          '[NOSTR] Publish finished but session $sessionGen was invalidated mid-flight',
        );
      }
      publishResult.fold(
        (ok) {
          if (ok.isEventAccepted == true) {
            AppLogger.debug(
              '[NOSTR] PUBLISH RESULT accepted=true eventId=${ok.eventId}',
            );
          } else {
            AppLogger.warning(
              '[NOSTR] PUBLISH RESULT accepted=false message=${ok.message}',
            );
            throw StateError('Relay rejected event: ${ok.message}');
          }
        },
        (failure) {
          AppLogger.error(
            '[NOSTR] PUBLISH FAILURE code=${failure.code} message=${failure.message}',
          );
          throw StateError(
            'Publish failed (${failure.code}): ${failure.message}',
          );
        },
      );
    } catch (e) {
      AppLogger.error(
        '[NOSTR] PUBLISH FAILURE message to ${AppLogger.redactNostrKey(recipientNostrPubkey)}: $e',
      );
      rethrow;
    }
  }

  /// Listen for incoming Messages (Kind 4444)
  Stream<NostrEvent> listenForIncomingMessages({DateTime? since}) {
    if (_nostrKeyPair == null) return const Stream.empty();
    final request = NostrRequest(
      filters: [
        NostrFilter(
          kinds: [4444],
          p: [_nostrKeyPair!.public], // Messages tagging us
          since: since ?? DateTime.now().subtract(const Duration(days: 30)),
        ),
      ],
    );

    final subResult = Nostr.instance.subscribeRequest(request);

    return subResult.fold(
      (subscription) => subscription.stream.where(isAuthenticNostrEvent),
      (failure) {
        AppLogger.warning('[NOSTR] Subscription failed: ${failure.message}');
        return const Stream.empty();
      },
    );
  }

  /// Broadcast an online/offline presence ping (Kind 21111)
  Future<bool> broadcastPing(
    String masterPublicKeyHex, {
    required int sessionGen,
    bool isOnline = true,
    bool isHidden = false,
    String? username,
    String? displayName,
    String? bio,
    String? masterSig,
    int? timestampMs,
  }) async {
    _ensureActive(sessionGen);
    // Authoritative Privacy Boundary: In hidden mode (or if suppressed), completely suppress relay pings (BUG 3)
    if (isHidden || _isPresenceSuppressed) {
      AppLogger.debug(
        '[NOSTR] Presence ping suppressed by authoritative privacy policy.',
      );
      return false;
    }
    final nowMs = timestampMs ?? DateTime.now().millisecondsSinceEpoch;
    final payload = {
      "masterKey": masterPublicKeyHex,
      "status": isOnline ? "online" : "offline",
      "isHidden": false,
      "ts": nowMs,
      "username": ?username,
      "displayName": ?displayName,
      "bio": ?bio,
      "masterSig": ?masterSig,
    };

    final event = NostrEvent.fromPartialData(
      kind: 21111,
      content: jsonEncode(payload),
      keyPairs: _nostrKeyPair!,
      tags: [
        ['master', masterPublicKeyHex],
        if (masterSig != null) ['masterSig', masterSig],
      ],
    );

    _ensureActive(sessionGen);

    try {
      AppLogger.debug(
        '[NOSTR] PUBLISH presence (isOnline: $isOnline, master: ${AppLogger.redactMasterKey(masterPublicKeyHex)}...)',
      );
      final publishResult = await Nostr.instance
          .publish(event)
          .timeout(const Duration(seconds: 10));
      _ensureActive(sessionGen);
      bool accepted = false;
      publishResult.fold(
        (ok) {
          accepted = ok.isEventAccepted ?? false;
          if (accepted) {
            AppLogger.debug(
              '[NOSTR] PUBLISH RESULT presence accepted=true (isOnline: $isOnline)',
            );
          } else {
            AppLogger.warning(
              '[NOSTR] PUBLISH RESULT presence accepted=false message=${ok.message}',
            );
          }
        },
        (failure) {
          AppLogger.error(
            '[NOSTR] PUBLISH FAILURE presence code=${failure.code} message=${failure.message}',
          );
        },
      );
      return accepted;
    } catch (e) {
      if (e is StateError) rethrow;
      AppLogger.error('[NOSTR] PUBLISH FAILURE presence: $e');
      return false;
    }
  }

  /// Listen for our App's Pings (21111) and Profile Metadata (0)
  Stream<NostrEvent> listenForPublicProfiles() {
    final request = NostrRequest(
      filters: [
        NostrFilter(
          kinds: [0],
          since: DateTime.now().subtract(
            const Duration(days: 7),
          ), // Discover announced profile metadata up to 7 days old
          limit: 150,
        ),
        NostrFilter(
          kinds: [21111],
          since: DateTime.now().subtract(const Duration(minutes: 30)), // 30-minute window to tolerate cross-device clock skew; stale heartbeats are filtered locally
        ),
      ],
    );

    final subResult = Nostr.instance.subscribeRequest(request);

    return subResult.fold(
      (subscription) => subscription.stream.where(isAuthenticNostrEvent),
      (failure) {
        AppLogger.warning(
          '[NOSTR] Profile subscription failed: ${failure.message}',
        );
        return const Stream.empty();
      },
    );
  }

  /// Broadcasts our Signal Protocol Prekey Bundle (Kind 10446)
  Future<bool> broadcastPreKeyBundle(
    String masterPublicKeyHex,
    Map<String, dynamic> payload, {
    required int sessionGen,
  }) async {
    _ensureActive(sessionGen);
    final payloadString = jsonEncode(payload);

    final event = NostrEvent.fromPartialData(
      kind: 10446,
      content: payloadString,
      keyPairs: _nostrKeyPair!,
      tags: [
        ['p', masterPublicKeyHex],
        ['p', _nostrKeyPair!.public],
        ['master', masterPublicKeyHex],
      ],
    );

    _ensureActive(sessionGen);
    AppLogger.debug(
      'Publishing 10446 PreKey Bundle to Nostr! Payload size: ${payloadString.length}',
    );
    try {
      final publishResult = await Nostr.instance
          .publish(event)
          .timeout(const Duration(seconds: 5));
      _ensureActive(sessionGen);
      bool accepted = false;
      publishResult.fold(
        (ok) {
          accepted = ok.isEventAccepted ?? false;
          if (accepted) {
            AppLogger.debug(
              '[NOSTR] PUBLISH RESULT prekey accepted=true eventId=${ok.eventId}',
            );
          } else {
            AppLogger.warning(
              '[NOSTR] PUBLISH RESULT prekey accepted=false message=${ok.message}',
            );
          }
        },
        (failure) {
          AppLogger.error(
            '[NOSTR] PUBLISH FAILURE prekey code=${failure.code} message=${failure.message}',
          );
        },
      );
      return accepted;
    } catch (e) {
      if (e is StateError) rethrow;
      AppLogger.error('Error publishing PreKey bundle: $e');
      return false;
    }
  }

  /// Fetches candidate PreKey bundles for a user across relays and returns them sorted by epoch descending
  Future<List<Map<String, dynamic>>> fetchUserPrekeyCandidates(
    String nostrPubKeyHex, {
    String? masterPubKeyHex,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    if (!isConnected) {
      try {
        await connectToRelays().timeout(const Duration(seconds: 3));
      } catch (_) {}
    }

    final completer = Completer<List<Map<String, dynamic>>>();
    StreamSubscription<NostrEvent>? streamSub;
    Timer? timeoutTimer;
    Timer? collectionDebounceTimer;
    final candidates = <Map<String, dynamic>>[];

    final filters = <NostrFilter>[
      NostrFilter(kinds: [10446, 14446], authors: [nostrPubKeyHex], limit: 5),
    ];
    if (masterPubKeyHex != null && masterPubKeyHex.isNotEmpty) {
      filters.add(
        NostrFilter(kinds: [10446, 14446], p: [masterPubKeyHex], limit: 5),
      );
    }
    final request = NostrRequest(filters: filters);
    AppLogger.debug(
      'fetchUserPrekeyCandidates -> Subscribing for 10446/14446 events from author ${AppLogger.redactNostrKey(nostrPubKeyHex)} (master: ${masterPubKeyHex != null ? AppLogger.redactMasterKey(masterPubKeyHex) : 'null'})',
    );

    final subResult = Nostr.instance.subscribeRequest(request);
    subResult.fold(
      (subscription) {
        void finish() {
          if (!completer.isCompleted) {
            timeoutTimer?.cancel();
            collectionDebounceTimer?.cancel();
            streamSub?.cancel();
            try {
              Nostr.instance.subscriptions.closeSubscription(
                subscription.subscriptionId,
              );
            } catch (_) {}

            // Sort candidates: highest bundleEpoch descending, then newest issuedAt/timestamp descending
            candidates.sort((a, b) {
              final epochA = a['bundleEpoch'] as int? ?? 0;
              final epochB = b['bundleEpoch'] as int? ?? 0;
              if (epochA != epochB) {
                return epochB.compareTo(epochA);
              }
              final tsA = a['issuedAt'] as int? ?? a['timestamp'] as int? ?? 0;
              final tsB = b['issuedAt'] as int? ?? b['timestamp'] as int? ?? 0;
              return tsB.compareTo(tsA);
            });

            completer.complete(candidates);
          }
        }

        streamSub = subscription.stream.listen((event) {
          try {
            AppLogger.debug(
              'fetchUserPrekeyCandidates -> Received event! size: ${event.content?.length} from author ${AppLogger.redactNostrKey(event.pubkey)}',
            );

            // 1. Author check: Event MUST be authored by the expected recipient's Nostr pubkey
            if (event.pubkey != nostrPubKeyHex) {
              AppLogger.debug(
                'fetchUserPrekeyCandidates -> Dropping event: author ${AppLogger.redactNostrKey(event.pubkey)} does not match expected ${AppLogger.redactNostrKey(nostrPubKeyHex)}',
              );
              return;
            }
            if (!isAuthenticNostrEvent(event)) {
              AppLogger.warning(
                'fetchUserPrekeyCandidates -> Dropping event with an invalid id or signature',
              );
              return;
            }

            final decoded = jsonDecode(event.content!);
            if (decoded is! Map<String, dynamic>) {
              return;
            }
            final map = Map<String, dynamic>.from(decoded);

            // 2. Master key check: If expected masterKey was provided, bundle's masterKey must match
            if (masterPubKeyHex != null && masterPubKeyHex.isNotEmpty) {
              final bundleMaster = map['masterKey'];
              if (bundleMaster != masterPubKeyHex) {
                AppLogger.debug(
                  'fetchUserPrekeyCandidates -> Dropping event: bundle masterKey ${AppLogger.redactMasterKey(bundleMaster?.toString())} does not match expected ${AppLogger.redactMasterKey(masterPubKeyHex)}',
                );
                return;
              }
            }

            // Tag with verified event author for downstream cryptographic verification
            map['_eventAuthor'] = event.pubkey;
            candidates.add(map);

            // Once we start receiving candidates, collect for a short debounce window (e.g. 1500ms) or up to 5 candidates
            if (candidates.length >= 5) {
              finish();
            } else {
              collectionDebounceTimer?.cancel();
              collectionDebounceTimer = Timer(
                const Duration(milliseconds: 1500),
                finish,
              );
            }
          } catch (e) {
            AppLogger.warning('Failed parsing PreKey bundle candidate: $e');
          }
        });

        // Overall timeout if no bundle found
        timeoutTimer = Timer(timeout, () {
          AppLogger.debug(
            'fetchUserPrekeyCandidates -> Completed collection after timeout (found ${candidates.length} candidates)',
          );
          finish();
        });
      },
      (failure) {
        completer.complete(candidates);
      },
    );

    return completer.future;
  }

  /// Fetches a specific user's PreKey bundle (returns candidate with highest epoch)
  Future<Map<String, dynamic>?> fetchUserPrekeys(
    String nostrPubKeyHex, {
    String? masterPubKeyHex,
  }) async {
    final candidates = await fetchUserPrekeyCandidates(
      nostrPubKeyHex,
      masterPubKeyHex: masterPubKeyHex,
    );
    return candidates.isNotEmpty ? candidates.first : null;
  }

  /// Broadcast standard Nostr Profile (Kind 0)
  /// Broadcast standard Nostr Profile (Kind 0)
  Future<void> broadcastProfileMetadata(
    String username,
    String masterPublicKeyHex, {
    String? displayName,
    String? bio,
    bool isHidden = false,
    required int sessionGen,
  }) async {
    _ensureActive(sessionGen);
    // Authoritative Privacy Boundary: Suppress public profile metadata publication when hidden (BUG 3)
    if (isHidden || _isPresenceSuppressed) {
      AppLogger.debug(
        '[NOSTR] Profile metadata broadcast suppressed by authoritative privacy policy.',
      );
      return;
    }
    final payload = jsonEncode({
      'name': username,
      'about': 'MNDO User',
      'masterKey': masterPublicKeyHex,
      'displayName': ?displayName,
      'bio': ?bio,
    });

    final event = NostrEvent.fromPartialData(
      kind: 0,
      content: payload,
      keyPairs: _nostrKeyPair!,
      tags: [
        ['master', masterPublicKeyHex],
      ],
    );

    _ensureActive(sessionGen);

    try {
      await Nostr.instance.publish(event);
      _ensureActive(sessionGen);
    } catch (e) {
      if (e is StateError) rethrow;
      AppLogger.error('Error publishing profile metadata: $e');
    }
  }

  /// Fetch a user's standard Nostr Profile (Kind 0)
  Future<Map<String, dynamic>?> fetchUserProfile(String nostrPubKeyHex) async {
    final completer = Completer<Map<String, dynamic>?>();
    StreamSubscription<NostrEvent>? streamSub;
    Timer? timeoutTimer;

    final request = NostrRequest(
      filters: [
        NostrFilter(kinds: [0], authors: [nostrPubKeyHex], limit: 1),
      ],
    );

    final subResult = Nostr.instance.subscribeRequest(request);
    subResult.fold(
      (subscription) {
        void finish(Map<String, dynamic>? result) {
          if (!completer.isCompleted) {
            timeoutTimer?.cancel();
            streamSub?.cancel();
            try {
              Nostr.instance.subscriptions.closeSubscription(
                subscription.subscriptionId,
              );
            } catch (_) {}
            completer.complete(result);
          }
        }

        streamSub = subscription.stream.listen((event) {
          try {
            if (event.pubkey != nostrPubKeyHex ||
                !isAuthenticNostrEvent(event)) {
              AppLogger.warning('Dropping unauthentic profile event');
              return;
            }
            final map = jsonDecode(event.content!);
            finish(map);
          } catch (e) {
            AppLogger.warning('Failed parsing Profile Metadata: $e');
          }
        });

        // Timeout if no profile found
        timeoutTimer = Timer(const Duration(seconds: 3), () {
          finish(null);
        });
      },
      (failure) {
        completer.complete(null);
      },
    );

    return completer.future;
  }
}
