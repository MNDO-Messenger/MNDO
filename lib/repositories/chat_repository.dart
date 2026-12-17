import 'package:drift/drift.dart';

import '../database/database.dart';
import '../models/discover_user.dart';
import '../models/chat_message.dart';
import '../models/media_payload.dart';
import '../services/account_session.dart';
import '../services/voice_note_service.dart';
import '../services/media_cache_manager.dart';
import '../services/app_logger.dart';

enum SaveMessageResult { inserted, identicalDuplicate, conflictingId, failed }

class ChatRepository {
  final AppDatabase db;
  final int sessionGeneration;

  ChatRepository(this.db, {int? sessionGeneration})
    : sessionGeneration = sessionGeneration ?? AccountSession.currentGeneration;

  void _ensureActive() {
    if (!AccountSession.isGenerationValid(sessionGeneration)) {
      throw StateError(
        'ChatRepository operation aborted: stale session generation $sessionGeneration (active: ${AccountSession.currentGeneration})',
      );
    }
  }

  Future<List<DiscoverUser>> getAllChats() async {
    _ensureActive();
    final savedChats = await db.getAllChats();
    _ensureActive();
    return savedChats
        .map(
          (chat) => DiscoverUser(
            masterPubKeyHex: chat.masterPubKeyHex,
            nostrPubKeyHex: chat.nostrPubKeyHex,
            username: chat.username,
            displayName: chat.displayName,
            bio: chat.bio,
            lastSeen: chat.lastSeen,
          ),
        )
        .toList();
  }

  Future<void> saveChat(DiscoverUser user) async {
    _ensureActive();
    await db.insertChat(
      ActiveChatsCompanion(
        masterPubKeyHex: Value(user.masterPubKeyHex),
        nostrPubKeyHex: Value(user.nostrPubKeyHex),
        username: Value(user.username),
        displayName: Value(user.displayName),
        bio: Value(user.bio),
        lastSeen: Value(user.lastSeen),
      ),
    );
    _ensureActive();
  }

  Future<List<ChatMessage>> getMessagesForChat(String nostrPubKey) async {
    _ensureActive();
    final messages = await db.getMessagesForChat(nostrPubKey);
    _ensureActive();
    return messages.map(_toMessage).toList();
  }

  ChatMessage _toMessage(ChatMessageRecord m) {
    MessageStatus status = MessageStatus.sent;
    try {
      status = MessageStatus.values.byName(m.status);
    } catch (_) {}
    if (status == MessageStatus.sending) {
      status = MessageStatus.failed;
    }
    return ChatMessage(
      messageId: m.messageId,
      text: m.messageText,
      isMe: m.isMe,
      timestamp: m.timestamp,
      status: status,
      replyToId: m.replyToId,
    );
  }

  Future<List<ChatMessage>> page(
    String peer, {
    ChatMessage? before,
    int limit = 50,
  }) async {
    _ensureActive();
    final query = db.select(db.chatMessages)
      ..where((m) => m.nostrPubKeyHex.equals(peer));
    if (before != null) {
      query.where(
        (m) =>
            m.timestamp.isSmallerThanValue(before.timestamp) |
            (m.timestamp.equals(before.timestamp) &
                m.messageId.isSmallerThanValue(before.messageId)),
      );
    }
    query.orderBy([
      (m) => OrderingTerm.desc(m.timestamp),
      (m) => OrderingTerm.desc(m.messageId),
    ]);
    query.limit(limit);
    final rows = await query.get();
    _ensureActive();
    return rows.map(_toMessage).toList();
  }

  Future<Map<String, ChatMessage>> latestByPeer() async {
    _ensureActive();
    final rows = await db
        .customSelect(
          'SELECT m.* FROM active_chats c JOIN chat_messages m ON m.id = '
          '(SELECT id FROM chat_messages WHERE nostr_pub_key_hex = c.nostr_pub_key_hex '
          'ORDER BY timestamp DESC, message_id DESC LIMIT 1)',
        )
        .get();
    _ensureActive();
    return {
      for (final row in rows)
        row.read<String>('nostr_pub_key_hex'): _toMessage(
          db.chatMessages.map(row.data),
        ),
    };
  }

  Future<Map<String, int>> unreadByPeer() async {
    _ensureActive();
    final rows = await db
        .customSelect(
          "SELECT nostr_pub_key_hex, COUNT(*) AS n FROM chat_messages WHERE is_me = 0 AND status != 'read' GROUP BY nostr_pub_key_hex",
        )
        .get();
    _ensureActive();
    return {
      for (final row in rows)
        row.read<String>('nostr_pub_key_hex'): row.read<int>('n'),
    };
  }

  Future<ChatMessage?> markIncomingRead(String peer) async {
    _ensureActive();
    return db.transaction(() async {
      _ensureActive();
      final table = db.chatMessages;
      final latest =
          await (db.select(table)
                ..where(
                  (m) => m.nostrPubKeyHex.equals(peer) & m.isMe.equals(false),
                )
                ..orderBy([
                  (m) => OrderingTerm.desc(m.timestamp),
                  (m) => OrderingTerm.desc(m.messageId),
                ])
                ..limit(1))
              .getSingleOrNull();
      await (db.update(table)..where(
            (m) =>
                m.nostrPubKeyHex.equals(peer) &
                m.isMe.equals(false) &
                m.status.equals('read').not(),
          ))
          .write(const ChatMessagesCompanion(status: Value('read')));
      return latest == null ? null : _toMessage(latest);
    });
  }

  Future<SaveMessageResult> saveMessage(
    String nostrPubKey,
    ChatMessage message,
  ) async {
    _ensureActive();
    final existing = await db.getMessageByMessageId(message.messageId);
    if (existing != null) {
      if (existing.nostrPubKeyHex == nostrPubKey &&
          existing.messageText == message.text &&
          existing.isMe == message.isMe) {
        // Identical replay: deduplicate safely without re-inserting or mutating
        return SaveMessageResult.identicalDuplicate;
      }
      // Conflicting reuse: reject without modifying or overwriting existing row
      AppLogger.warning(
        '[REPO] Conflicting messageId reuse rejected for id=${message.messageId}',
      );
      return SaveMessageResult.conflictingId;
    }

    try {
      await db.insertMessage(
        ChatMessagesCompanion.insert(
          messageId: message.messageId,
          nostrPubKeyHex: nostrPubKey,
          messageText: message.text,
          isMe: message.isMe,
          timestamp: message.timestamp,
          status: Value(message.status.name),
          replyToId: Value(message.replyToId),
        ),
      );
      _ensureActive();
      return SaveMessageResult.inserted;
    } catch (e) {
      _ensureActive();
      if (_isUniqueConstraintException(e)) {
        // Handle concurrent insert collision where another caller won the insert race
        final winner = await db.getMessageByMessageId(message.messageId);
        if (winner != null) {
          if (winner.nostrPubKeyHex == nostrPubKey &&
              winner.messageText == message.text &&
              winner.isMe == message.isMe) {
            return SaveMessageResult.identicalDuplicate;
          }
          AppLogger.warning(
            '[REPO] Concurrent race: Conflicting messageId reuse rejected for id=${message.messageId}',
          );
          return SaveMessageResult.conflictingId;
        }
      }
      // Unrelated database failures must not be swallowed; surface as error
      rethrow;
    }
  }

  bool _isUniqueConstraintException(Object e) {
    final str = e.toString().toLowerCase();
    return str.contains('unique constraint failed') ||
        str.contains('sqlite_constraint_unique') ||
        str.contains('code 2067') ||
        str.contains('resultcode: 2067') ||
        str.contains('resultcode: 19');
  }

  Future<void> updateMessageStatus(
    String messageId,
    MessageStatus status,
  ) async {
    _ensureActive();
    await db.updateMessageStatus(messageId, status.name);
    _ensureActive();
  }

  Future<void> updateMessageContent(String messageId, String newText) async {
    _ensureActive();
    await db.updateMessageContent(messageId, newText);
    _ensureActive();
  }

  Future<ChatMessageRecord?> getMessageByMessageId(String messageId) async {
    _ensureActive();
    final record = await db.getMessageByMessageId(messageId);
    _ensureActive();
    return record;
  }

  Future<int> markMessagesReadUpTo(
    String peerNostrPubKey,
    DateTime timestamp,
  ) async {
    _ensureActive();
    final count = await db.transaction(() async {
      final count = await db.markMessagesReadUpTo(peerNostrPubKey, timestamp);
      await db.customStatement(
        'DELETE FROM outbox_messages WHERE recipient_nostr_pub_key = ? AND message_id IN '
        '(SELECT message_id FROM chat_messages WHERE nostr_pub_key_hex = ? AND is_me = 1 AND timestamp <= ?)',
        [
          peerNostrPubKey,
          peerNostrPubKey,
          timestamp.millisecondsSinceEpoch ~/ 1000,
        ],
      );
      return count;
    });
    _ensureActive();
    return count;
  }

  Future<void> deleteMessage(String messageId) async {
    _ensureActive();
    final record = await db.getMessageByMessageId(messageId);
    if (record != null) {
      if (VoiceNotePayload.isVoiceNote(record.messageText)) {
        final payload = VoiceNotePayload.tryParse(record.messageText);
        if (payload != null && payload.fileHash.isNotEmpty) {
          await VoiceNoteCacheManager().deleteForHash(payload.fileHash);
        }
      } else if (MediaPayload.isMedia(record.messageText)) {
        final payload = MediaPayload.tryParse(record.messageText);
        if (payload != null && payload.fileHash.isNotEmpty) {
          await MediaCacheManager().deleteForHash(payload.fileHash);
        }
      }
    }
    await db.deleteMessageByMessageId(messageId);
    _ensureActive();
  }

  Future<void> clearAll() async {
    _ensureActive();
    await db.clearChats();
    await db.clearMessages();
    await db.clearOutbox();
    try {
      await VoiceNoteCacheManager().cleanupAll();
    } catch (_) {}
    try {
      await MediaCacheManager().cleanupAll();
    } catch (_) {}
    _ensureActive();
  }

  Future<DateTime?> getLatestMessageTimestamp() async {
    _ensureActive();
    final ts = await db.getLatestMessageTimestamp();
    _ensureActive();
    return ts;
  }

  static const Duration defaultOutboxTtl = Duration(days: 7);

  // Outbox operations
  Future<void> enqueueOutbox({
    required String messageId,
    required String recipientNostrPubKey,
    required String payloadJson,
    DateTime? createdAt,
    Duration ttl = defaultOutboxTtl,
    DateTime? expiresAt,
  }) async {
    _ensureActive();
    final now = createdAt ?? DateTime.now();
    final effectiveExpiresAt = expiresAt ?? now.add(ttl);
    await db.enqueueOutboxMessage(
      OutboxMessagesCompanion.insert(
        messageId: messageId,
        recipientNostrPubKey: recipientNostrPubKey,
        payloadJson: payloadJson,
        createdAt: now,
        expiresAt: effectiveExpiresAt,
        status: const Value('pending'),
      ),
    );
    _ensureActive();
  }

  Future<int> markExpiredOutboxMessages(DateTime now) async {
    _ensureActive();
    final count = await db.markExpiredOutboxMessages(now);
    _ensureActive();
    return count;
  }

  Future<List<OutboxRecord>> getPendingOutboxMessages() async {
    _ensureActive();
    final records = await db.getPendingOutboxMessages();
    _ensureActive();
    return records;
  }

  Future<OutboxRecord?> getOutboxRecord(String messageId) async {
    _ensureActive();
    final record = await db.getOutboxMessage(messageId);
    _ensureActive();
    return record;
  }

  Future<void> deleteFromOutbox(String messageId) async {
    _ensureActive();
    await db.deleteOutboxMessage(messageId);
    _ensureActive();
  }

  Future<void> updateOutboxAttempt(
    String messageId, {
    required int attempts,
    required DateTime lastAttemptAt,
    required String status,
  }) async {
    _ensureActive();
    await db.updateOutboxAttempt(
      messageId,
      attempts: attempts,
      lastAttemptAt: lastAttemptAt,
      status: status,
    );
    _ensureActive();
  }

  Future<List<OutboxRecord>> getUndeliveredMessagesForPeer(
    String recipientNostrPubKey,
  ) async {
    _ensureActive();
    final records = await db.getUndeliveredMessagesForPeer(
      recipientNostrPubKey,
    );
    _ensureActive();
    return records;
  }

  Future<void> updateOutboxStatus(
    String messageId, {
    required String status,
    int? attempts,
    DateTime? lastAttemptAt,
  }) async {
    _ensureActive();
    await db.updateOutboxStatus(
      messageId,
      status: status,
      attempts: attempts,
      lastAttemptAt: lastAttemptAt,
    );
    _ensureActive();
  }

  /// Completely shreds all chat messages, outbox items, and associated
  /// decrypted media/voice files on disk for [peerNostrPubKey].
  Future<void> clearChatForPeer(String peerNostrPubKey) async {
    _ensureActive();

    // Step 1: Read all messages to discover all associated media and voice note hashes
    final existingMessages = await db.getMessagesForChat(peerNostrPubKey);
    _ensureActive();

    final mediaCache = MediaCacheManager();
    final voiceCache = VoiceNoteCacheManager();

    // Step 2: Physical Disk Shredder - unlink all decrypted files and voice recordings
    for (final msg in existingMessages) {
      if (MediaPayload.isMedia(msg.messageText)) {
        final payload = MediaPayload.tryParse(msg.messageText);
        if (payload != null && payload.fileHash.isNotEmpty) {
          try {
            await mediaCache.deleteForHash(payload.fileHash);
          } catch (_) {}
          if (payload.localPath != null && payload.localPath!.isNotEmpty) {
            try {
              await mediaCache.deleteFile(payload.localPath!);
            } catch (_) {}
          }
        }
      } else if (VoiceNotePayload.isVoiceNote(msg.messageText)) {
        final payload = VoiceNotePayload.tryParse(msg.messageText);
        if (payload != null && payload.fileHash.isNotEmpty) {
          try {
            await voiceCache.deleteForHash(payload.fileHash);
          } catch (_) {}
          if (payload.localPath != null && payload.localPath!.isNotEmpty) {
            try {
              await voiceCache.deleteFile(payload.localPath!);
            } catch (_) {}
          }
        }
      }
    }

    // Step 3: Database Deletion - permanently delete all rows from chat_messages and outbox_messages
    await db.deleteMessagesForChat(peerNostrPubKey);
    _ensureActive();
    await db.deleteOutboxForPeer(peerNostrPubKey);
    _ensureActive();

    // Step 4: Reclaim SQLite empty pages
    await db.vacuumDatabase();
    _ensureActive();
  }
}
