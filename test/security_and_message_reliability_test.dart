import 'dart:convert';

import 'package:dart_nostr/dart_nostr.dart';
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:aisat_connect/database/database.dart';
import 'package:aisat_connect/models/chat_message.dart';
import 'package:aisat_connect/models/media_payload.dart';
import 'package:aisat_connect/providers/auth_provider.dart';
import 'package:aisat_connect/providers/chat_provider.dart';
import 'package:aisat_connect/repositories/chat_repository.dart';
import 'package:aisat_connect/services/account_session.dart';
import 'package:aisat_connect/services/crypto_service.dart';
import 'package:aisat_connect/services/nostr_event_verifier.dart';
import 'package:aisat_connect/services/nostr_relay_service.dart';
import 'package:aisat_connect/services/sensitive_clipboard.dart';
import 'package:aisat_connect/services/signal_messaging_service.dart';
import 'package:aisat_connect/services/signal_store.dart';

class _TestAuth extends ChangeNotifier implements AuthProvider {
  _TestAuth(this.masterPublicKeyHex);

  @override
  String? masterPublicKeyHex;

  @override
  CryptoService cryptoService = CryptoService();

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// Shares published key bundles between test users.
class _FakeNetwork {
  final Map<String, Map<String, dynamic>> bundles = {};
  bool isOnline = true;
}

class _FakeRelay implements NostrRelayService {
  _FakeRelay(this.network, this.publicHex);

  final _FakeNetwork network;

  @override
  final String publicHex;

  @override
  Future<bool> broadcastPreKeyBundle(
    String masterPublicKeyHex,
    Map<String, dynamic> payload, {
    required int sessionGen,
  }) async {
    network.bundles[publicHex] =
        jsonDecode(jsonEncode(payload)) as Map<String, dynamic>;
    return true;
  }

  @override
  Future<List<Map<String, dynamic>>> fetchUserPrekeyCandidates(
    String nostrPubKeyHex, {
    String? masterPubKeyHex,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final bundle = network.bundles[nostrPubKeyHex];
    if (!network.isOnline || bundle == null) return [];
    return [
      {...bundle, '_eventAuthor': nostrPubKeyHex},
    ];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _CountingSignalService extends SignalMessagingService {
  _CountingSignalService({
    required super.signalStore,
    required super.nostrService,
    required super.masterPublicKeyHex,
    super.masterKeyPair,
  });

  int decryptCalls = 0;
  final List<String> receiptTargets = [];
  final List<(String, Map<String, dynamic>?)> sent = [];

  @override
  Future<(String, String, DateTime?, String?, bool)?> decryptMessage(
    String senderNostrPubKey,
    Map<String, dynamic> map,
  ) {
    decryptCalls++;
    return super.decryptMessage(senderNostrPubKey, map);
  }

  @override
  Future<String> sendMessage(
    String recipientNostrPubKey,
    String text, {
    DateTime? sentAt,
    String? messageId,
    String type = 'text',
    Map<String, dynamic>? extraBody,
    String? replyToId,
  }) async {
    sent.add((type, extraBody));
    if (type == 'receipt') {
      receiptTargets.add(extraBody?['targetId'] as String? ?? '');
    }
    return messageId ?? 'receipt';
  }
}

class _User {
  _User(this.nostrKeys, this.master, this.db, this.signal);

  final NostrKeyPairs nostrKeys;
  final String master;
  final AppDatabase db;
  final _CountingSignalService signal;

  String get nostr => nostrKeys.public;

  ChatProvider newChatProvider() => ChatProvider(
    chatRepo: ChatRepository(db),
    authProvider: _TestAuth(master),
    signalService: signal,
  );

  static Future<_User> create(_FakeNetwork network, String nostrPrivate) async {
    final crypto = CryptoService();
    final masterKeyPair = await crypto.generateMasterKeyPair(
      crypto.generateMnemonic(),
    );
    final master = (await masterKeyPair.extractPublicKey()).bytes
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    final nostrKeys = NostrKeyPairs(private: nostrPrivate);
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    final signal = _CountingSignalService(
      signalStore: SignalStore(db, generateIdentityKeyPair(), 1234),
      nostrService: _FakeRelay(network, nostrKeys.public),
      masterPublicKeyHex: master,
      masterKeyPair: masterKeyPair,
    );
    await signal.generateAndBroadcastPreKeys();
    return _User(nostrKeys, master, db, signal);
  }

  Future<NostrEvent> encryptFor(_User peer, String text, String id) async {
    await signal.fetchAndEstablishSession(peer.nostr);
    final (_, payload) = await signal.prepareEncryptedPayload(
      peer.nostr,
      text,
      messageId: id,
    );
    return wrap(peer, payload);
  }

  NostrEvent wrap(_User peer, Map<String, dynamic> payload, {DateTime? at}) =>
      NostrEvent.fromPartialData(
        kind: 4444,
        content: jsonEncode(payload),
        keyPairs: nostrKeys,
        createdAt: at,
        tags: [
          ['p', peer.nostr],
        ],
      );

  Future<void> close() async {
    signal.dispose();
    await db.close();
  }
}

NostrEvent _copy(
  NostrEvent e, {
  String? content,
  String? pubkey,
  String? sig,
}) => NostrEvent(
  id: e.id,
  kind: e.kind,
  content: content ?? e.content,
  sig: sig ?? e.sig,
  pubkey: pubkey ?? e.pubkey,
  createdAt: e.createdAt,
  tags: e.tags,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Notices', () {
    test('an image named like a screenshot is not a screenshot notice', () {
      final message = ChatMessage(
        text: MediaPayload(
          mediaType: 'image',
          url: 'https://example.com/a',
          fileHash: 'a' * 64,
          fileName: 'Screenshot_20261230.png',
        ).serialize(),
        isMe: false,
        timestamp: DateTime.now(),
      );
      expect(message.isScreenshotNotice, isFalse);
      expect(MediaPayload.tryParse(message.text)?.isImage, isTrue);
    });

    test('normal text that mentions a screenshot is not a notice', () {
      for (final text in ['send me a screenshot', 'Screenshot please']) {
        final message = ChatMessage(
          text: text,
          isMe: true,
          timestamp: DateTime.now(),
        );
        expect(message.isScreenshotNotice, isFalse);
      }
    });

    test('real notices are still recognised', () {
      for (final text in [
        ChatMessage.localScreenshotNotice,
        ChatMessage.peerScreenshotNotice,
      ]) {
        final message = ChatMessage(
          text: text,
          isMe: false,
          timestamp: DateTime.now(),
        );
        expect(message.isScreenshotNotice, isTrue);
      }
    });
  });

  group('Relay event verification', () {
    final keys = NostrKeyPairs(private: '11' * 32);
    final event = NostrEvent.fromPartialData(
      kind: 0,
      content: '{"name":"alice","bio":"línea\\n☕"}',
      keyPairs: keys,
      tags: [
        ['master', 'abc'],
      ],
    );

    test('accepts genuine events and rejects forged ones', () {
      final mallory = NostrKeyPairs(private: '22' * 32);
      expect(isAuthenticNostrEvent(event), isTrue);
      expect(
        isAuthenticNostrEvent(_copy(event, content: '{"name":"eve"}')),
        isFalse,
      );
      expect(
        isAuthenticNostrEvent(_copy(event, pubkey: mallory.public)),
        isFalse,
      );
      expect(isAuthenticNostrEvent(_copy(event, sig: '00' * 64)), isFalse);
      expect(isAuthenticNostrEvent(_copy(event, sig: 'junk')), isFalse);
    });

    test('queue drops forged events and keeps the order', () async {
      final received = <String?>[];
      final queue = NostrEventVerificationQueue((e) => received.add(e.content));
      for (var i = 0; i < 5; i++) {
        final genuine = NostrEvent.fromPartialData(
          kind: 4444,
          content: '$i',
          keyPairs: keys,
        );
        queue.add(genuine);
        queue.add(_copy(genuine, content: 'forged $i'));
      }
      final deadline = DateTime.now().add(const Duration(seconds: 20));
      while (received.length < 5 && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(received, ['0', '1', '2', '3', '4']);
    });
  });

  group('Two users', () {
    late _FakeNetwork network;
    late _User alice;
    late _User bob;

    setUp(() async {
      AccountSession.resetForTesting();
      SharedPreferences.setMockInitialValues({});
      network = _FakeNetwork();
      alice = await _User.create(network, '33' * 32);
      bob = await _User.create(network, '44' * 32);
    });

    tearDown(() async {
      await alice.close();
      await bob.close();
    });

    test(
      'a brand new account can be contacted, also by old versions',
      () async {
        final bundle = network.bundles[bob.nostr]!;
        final signedId = (bundle['signedPreKey'] as Map)['id'];
        final oneTimeIds = (bundle['oneTimePreKeys'] as List)
            .map((k) => (k as Map)['id'])
            .toList();
        expect(oneTimeIds, isNotEmpty);
        expect(oneTimeIds, isNot(contains(signedId)));
        expect(await alice.signal.fetchAndEstablishSession(bob.nostr), isTrue);
      },
    );

    test('first message from an unknown sender is saved', () async {
      final event = await alice.encryptFor(bob, 'hello bob', 'first-1');
      final chat = bob.newChatProvider();

      await chat.handleIncomingEventForTest(event);

      expect(chat.getMessagesFor(alice.nostr).single.text, 'hello bob');
      expect(chat.activeChats.single.masterPubKeyHex, alice.master);
    });

    test('first message survives a failed sender lookup', () async {
      final event = await alice.encryptFor(bob, 'hello bob', 'first-2');
      network.isOnline = false;
      final chat = bob.newChatProvider();
      await chat.handleIncomingEventForTest(event);
      expect(bob.signal.decryptCalls, 0);
      expect(bob.signal.receiptTargets, isEmpty);

      // The same event arrives again after a restart, with the network back.
      network.isOnline = true;
      final restarted = _CountingSignalService(
        signalStore: bob.signal.signalStore,
        nostrService: bob.signal.nostrService,
        masterPublicKeyHex: bob.master,
      );
      final chatAfterRestart = ChatProvider(
        chatRepo: ChatRepository(bob.db),
        authProvider: _TestAuth(bob.master),
        signalService: restarted,
      );
      await chatAfterRestart.handleIncomingEventForTest(event);
      expect(
        chatAfterRestart.getMessagesFor(alice.nostr).single.text,
        'hello bob',
      );
      restarted.dispose();
    });

    test('an event is not handled again after a restart', () async {
      final event = await alice.encryptFor(bob, 'once', 'once-1');
      await bob.newChatProvider().handleIncomingEventForTest(event);
      expect(bob.signal.decryptCalls, 1);

      await bob.newChatProvider().handleIncomingEventForTest(event);
      expect(bob.signal.decryptCalls, 1);
    });

    test('screenshot notices are sent and received encrypted', () async {
      final bobChat = bob.newChatProvider();
      await bobChat.handleIncomingEventForTest(
        await alice.encryptFor(bob, 'hello', 'hello-1'),
      );

      await alice.newChatProvider().notifyScreenshotTaken(bob.nostr);
      final (type, body) = alice.signal.sent.single;
      expect(type, 'control');
      expect(body, {'control': 'SCREENSHOT_TAKEN'});

      final (_, payload) = await alice.signal.prepareEncryptedPayload(
        bob.nostr,
        ChatMessage.peerScreenshotNotice,
        type: type,
        extraBody: body,
      );
      expect(jsonEncode(payload), isNot(contains('SCREENSHOT')));
      await bobChat.handleIncomingEventForTest(alice.wrap(bob, payload));

      final history = bobChat.getMessagesFor(alice.nostr);
      expect(history, hasLength(2));
      expect(history.where((m) => m.isScreenshotNotice), hasLength(1));
    });

    test(
      'a screenshot notice is not sent without an encrypted session',
      () async {
        await alice.newChatProvider().notifyScreenshotTaken(bob.nostr);
        expect(alice.signal.sent, isEmpty);
      },
    );

    test('a delivery receipt works for a message that is not loaded', () async {
      final aliceChat = alice.newChatProvider();
      await ChatRepository(alice.db).saveMessage(
        bob.nostr,
        ChatMessage(
          messageId: 'old-1',
          text: 'old',
          isMe: true,
          timestamp: DateTime(2026),
        ),
      );
      await bob.signal.fetchAndEstablishSession(alice.nostr);
      final (_, payload) = await bob.signal.prepareEncryptedPayload(
        alice.nostr,
        '',
        type: 'receipt',
        extraBody: {'targetId': 'old-1', 'status': 'delivered'},
      );
      await aliceChat.handleIncomingEventForTest(bob.wrap(alice, payload));
      final saved = await alice.db.getMessageByMessageId('old-1');
      expect(saved!.status, 'delivered');
    });

    test('a resent message is acknowledged only if it was saved', () async {
      final first = await alice.encryptFor(bob, 'saved', 'saved-1');
      final payload = jsonDecode(first.content!) as Map<String, dynamic>;
      final chat = bob.newChatProvider();
      await chat.handleIncomingEventForTest(first);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      bob.signal.receiptTargets.clear();

      NostrEvent resend(int minutes) => alice.wrap(
        bob,
        payload,
        at: DateTime.now().add(Duration(minutes: minutes)),
      );
      await chat.handleIncomingEventForTest(resend(1));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(bob.signal.receiptTargets, ['saved-1']);

      bob.signal.receiptTargets.clear();
      await bob.db.deleteMessageByMessageId('saved-1');
      await chat.handleIncomingEventForTest(resend(2));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(bob.signal.receiptTargets, isEmpty);
    });

    test('both users see the same safety number', () async {
      await alice.signal.fetchAndEstablishSession(bob.nostr);
      await bob.signal.fetchAndEstablishSession(alice.nostr);

      final aliceView = await alice.signal.computeSafetyNumber(bob.nostr);
      final bobView = await bob.signal.computeSafetyNumber(alice.nostr);
      expect(aliceView, hasLength(60));
      expect(aliceView, bobView);

      // A swapped key must change the number.
      alice.signal.markIdentityBlockedForTesting(bob.nostr);
      expect(await alice.signal.computeSafetyNumber(bob.nostr), isNot(bobView));
    });
  });

  test('the connection watchdog runs again after logout and login', () async {
    AccountSession.resetForTesting();
    final nostr = NostrRelayService()
      ..transportDisconnectOverride = () async {};
    addTearDown(() {
      nostr.disposeSubscriptions();
      nostr.transportDisconnectOverride = null;
    });

    nostr.initKeys('aa' * 32);
    nostr.enableWatchdog();
    expect(nostr.isWatchdogRunning, isTrue);

    await nostr.teardownSession();
    expect(nostr.isWatchdogRunning, isFalse);

    nostr.initKeys('bb' * 32);
    expect(nostr.isWatchdogRunning, isTrue);
  });

  group('Sensitive clipboard', () {
    String? clipboard;

    setUp(() {
      clipboard = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.setData') {
              clipboard = (call.arguments as Map)['text'] as String?;
            } else if (call.method == 'Clipboard.getData') {
              return {'text': clipboard};
            }
            return null;
          });
    });

    test('clears the secret but not something copied later', () async {
      const delay = Duration(milliseconds: 20);
      await SensitiveClipboard.copy('secret words', clearAfter: delay);
      expect(clipboard, 'secret words');
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(clipboard, '');

      await SensitiveClipboard.copy('secret words', clearAfter: delay);
      clipboard = 'something else';
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(clipboard, 'something else');
    });
  });
}
