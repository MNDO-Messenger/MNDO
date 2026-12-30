import 'mndo_message_envelope.dart';

enum MessageStatus { sending, sent, delivered, read, failed, expired }

class ChatMessage {
  static const String localScreenshotNotice = '📷 You took a screenshot';
  static const String peerScreenshotNotice = '📷 Screenshot was taken';
  static const String identityChangedNotice =
      "⚠️ Security Notice: Peer's Signal identity key changed. Messages are paused to protect your privacy. Tap to verify Safety Number.";

  final String messageId;
  String text;
  final bool isMe;
  final DateTime timestamp;
  MessageStatus status;
  final String? replyToId;

  ChatMessage({
    String? messageId,
    required this.text,
    required this.isMe,
    required this.timestamp,
    this.status = MessageStatus.sent,
    this.replyToId,
  }) : messageId = (messageId != null && messageId.trim().isNotEmpty)
           ? messageId
           : MndoMessageEnvelope.generateMessageId('msg');

  /// Exact matches only: a file name or a normal message may also contain
  /// words such as "screenshot".
  bool get isScreenshotNotice =>
      text == localScreenshotNotice || text == peerScreenshotNotice;

  bool get isIdentityChangedNotice => text == identityChangedNotice;
}
