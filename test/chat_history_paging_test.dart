import 'package:aisat_connect/database/database.dart';
import 'package:aisat_connect/models/chat_message.dart';
import 'package:aisat_connect/models/discover_user.dart';
import 'package:aisat_connect/repositories/chat_repository.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('equal timestamps span pages without gaps, and marking read includes unloaded messages', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final repo = ChatRepository(db);
    final timestamp = DateTime.utc(2026);
    await repo.saveChat(
      DiscoverUser(
        masterPubKeyHex: 'master',
        nostrPubKeyHex: 'peer',
        username: 'name',
        lastSeen: timestamp,
      ),
    );
    for (var i = 0; i < 121; i++) {
      await repo.saveMessage(
        'peer',
        ChatMessage(
          messageId: i.toString().padLeft(3, '0'),
          text: 'hello $i',
          isMe: false,
          timestamp: timestamp,
          status: MessageStatus.delivered,
        ),
      );
    }
    expect((await repo.latestByPeer())['peer']?.messageId, '120');
    expect(await repo.unreadByPeer(), {'peer': 121});
    final first = await repo.page('peer');
    final second = await repo.page('peer', before: first.last);
    final third = await repo.page('peer', before: second.last);
    expect([first.length, second.length, third.length], [50, 50, 21]);
    expect(
      [...first, ...second, ...third].map((m) => m.messageId).toSet(),
      hasLength(121),
    );
    expect((await repo.markIncomingRead('peer'))?.messageId, '120');
    expect(await repo.unreadByPeer(), isEmpty);
  });
}
