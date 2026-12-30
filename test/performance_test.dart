import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:aisat_connect/database/database.dart';
import 'package:aisat_connect/models/chat_message.dart';
import 'package:aisat_connect/providers/auth_provider.dart';
import 'package:aisat_connect/providers/chat_provider.dart';
import 'package:aisat_connect/repositories/chat_repository.dart';
import 'package:aisat_connect/services/account_session.dart';
import 'package:aisat_connect/services/crypto_service.dart';
import 'package:aisat_connect/services/media_crypto.dart';

class _TestAuth extends ChangeNotifier implements AuthProvider {
  @override
  String? masterPublicKeyHex = 'me';

  @override
  CryptoService cryptoService = CryptoService();

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Loading long chats in parts', () {
    const peer = 'peer';
    final start = DateTime(2026, 1, 1);
    late AppDatabase db;
    late ChatRepository repo;
    late ChatProvider chat;

    // Three messages share each second, so pages also end between equal times
    ChatMessage message(int i, {bool isMe = false}) => ChatMessage(
      messageId: 'm$i',
      text: 'text $i',
      isMe: isMe,
      timestamp: start.add(Duration(seconds: i ~/ 3)),
    );
    List<String> loadedIds() => [
      for (final m in chat.getMessagesFor(peer)) m.messageId,
    ];

    setUp(() async {
      AccountSession.resetForTesting();
      SharedPreferences.setMockInitialValues({});
      db = AppDatabase.forTesting(NativeDatabase.memory());
      repo = ChatRepository(db);
      for (var i = 0; i < 130; i++) {
        await repo.saveMessage(peer, message(i));
      }
      chat = ChatProvider(
        chatRepo: repo,
        authProvider: _TestAuth(),
        signalService: null,
      );
      await chat.markChatAsRead(peer);
    });

    tearDown(() => db.close());

    test('loads the newest page first and then all older ones', () async {
      expect(loadedIds(), [for (var i = 80; i < 130; i++) 'm$i']);

      // Repeated requests while scrolling load a page only once
      await Future.wait([
        chat.loadOlderMessages(peer),
        chat.loadOlderMessages(peer),
      ]);
      expect(loadedIds(), [for (var i = 30; i < 130; i++) 'm$i']);

      await chat.loadOlderMessages(peer);
      await chat.loadOlderMessages(peer);
      expect(loadedIds(), [for (var i = 0; i < 130; i++) 'm$i']);
    });

    test('a late old message does not hide the ones around it', () async {
      final late = ChatMessage(
        messageId: 'late',
        text: 'late',
        isMe: false,
        timestamp: start.add(const Duration(seconds: 5)),
      );
      await chat.addMessage(peer, late);
      expect(loadedIds().first, 'late');

      for (var i = 0; i < 3; i++) {
        await chat.loadOlderMessages(peer);
      }
      expect(loadedIds(), hasLength(131));
      expect(loadedIds().toSet(), hasLength(131));
      final times = [for (final m in chat.getMessagesFor(peer)) m.timestamp];
      expect(times, [...times]..sort());
    });

    test(
      'opening a chat also marks messages that are not loaded as read',
      () async {
        await pumpEventQueue();
        final oldest = await repo.getMessageByMessageId('m0');
        expect(oldest!.status, 'read');
      },
    );

    test('clearing a chat does not bring old messages back', () async {
      final loading = chat.loadOlderMessages(peer);
      await chat.clearConversation(peer);
      await loading;
      await chat.loadOlderMessages(peer);
      expect(loadedIds(), isEmpty);
    });

    test('finding the messages of a chat uses an index', () async {
      final plan = await db
          .customSelect(
            'EXPLAIN QUERY PLAN SELECT * FROM chat_messages '
            "WHERE nostr_pub_key_hex = 'peer' "
            'ORDER BY timestamp DESC, id DESC LIMIT 50',
          )
          .get();
      final details = plan.map((row) => row.read<String>('detail')).join('\n');
      expect(details, contains('idx_chat_messages_peer_time'));
      expect(details, isNot(contains('TEMP B-TREE')));
    });
  });

  group('Media encryption on another thread', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('mndo_media'));
    tearDown(() => dir.deleteSync(recursive: true));

    test('a photo can be decrypted again and has a preview', () async {
      final photo = img.encodePng(img.Image(width: 80, height: 40));
      final file = File('${dir.path}/photo.png')..writeAsBytesSync(photo);

      final encrypted = await encryptMediaFile(file.path, isImage: true);
      expect(encrypted.cipherText, isNot(photo));
      expect(encrypted.preview!.width, 80);
      expect(encrypted.preview!.height, 40);
      final thumbnail = img.decodeJpg(
        base64Decode(encrypted.preview!.thumbnail),
      )!;
      expect((thumbnail.width, thumbnail.height), (32, 16));

      Future<Uint8List?> decrypt(List<int> data, {List<int>? mac}) =>
          decryptMedia(
            data,
            fileHash: encrypted.fileHash,
            key: encrypted.key,
            nonce: encrypted.nonce,
            mac: mac ?? encrypted.mac,
          );
      expect(await decrypt(encrypted.cipherText), photo);
      expect(await decrypt([...encrypted.cipherText]..[0] ^= 1), isNull);
      await expectLater(
        decrypt(encrypted.cipherText, mac: List.filled(16, 0)),
        throwsA(anything),
      );
    });
  });
}
