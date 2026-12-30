import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import 'app_logger.dart';

/// Shows a system notification for messages that arrive while the app is not on
/// screen. The operating system may store notifications, so they never contain
/// message text or keys.
class NotificationService {
  NotificationService._() : _plugin = FlutterLocalNotificationsPlugin();
  static final NotificationService _instance = NotificationService._();
  factory NotificationService() => _instance;

  @visibleForTesting
  NotificationService.withPlugin(this._plugin);

  final FlutterLocalNotificationsPlugin _plugin;
  bool _isStarted = false;
  late String Function(String nostrPubKey) _nameOf;
  late void Function(String nostrPubKey) _onOpenChat;

  /// One notification per chat. The ids only mean something in this session.
  final Map<String, int> _idByChat = {};
  int _nextId = 1;
  static const int _connectedId = 1000000;

  /// Runs calls in order, so that a chat being read always removes its
  /// notification.
  Future<void> _queue = Future.value();

  Future<void> start({
    required String Function(String nostrPubKey) nameOf,
    required void Function(String nostrPubKey) onOpenChat,
  }) {
    _nameOf = nameOf;
    _onOpenChat = onOpenChat;
    return _enqueue(() async {
      const darwin = DarwinInitializationSettings(
        requestAlertPermission: false,
        requestBadgePermission: false,
        requestSoundPermission: false,
      );
      await _plugin.initialize(
        settings: const InitializationSettings(
          android: AndroidInitializationSettings('ic_notification'),
          iOS: darwin,
          macOS: darwin,
          linux: LinuxInitializationSettings(defaultActionName: 'Open'),
          windows: WindowsInitializationSettings(
            appName: 'MNDO',
            appUserModelId: 'com.aisatconnect.mndo',
            guid: '0bee7292-dd5f-4b20-a38c-591b5a0d7604',
            groupName: 'messages',
          ),
        ),
        onDidReceiveNotificationResponse: _handleTap,
      );
      _isStarted = true;
      // Tapping one from an earlier session could open the wrong chat
      await _plugin.cancelAll();
    });
  }

  /// Asks once; the system remembers the answer.
  Future<void> requestPermission() => _enqueue(() async {
    if (!_isStarted) return;
    await _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >()
        ?.requestNotificationsPermission();
    await _plugin
        .resolvePlatformSpecificImplementation<
          IOSFlutterLocalNotificationsPlugin
        >()
        ?.requestPermissions(alert: true, badge: true, sound: true);
    await _plugin
        .resolvePlatformSpecificImplementation<
          MacOSFlutterLocalNotificationsPlugin
        >()
        ?.requestPermissions(alert: true, badge: true, sound: true);
  });

  Future<void> showMessage(String nostrPubKey, {required int unreadCount}) =>
      _enqueue(() async {
        if (!_isStarted) return;
        final id = _idByChat.putIfAbsent(nostrPubKey, () => _nextId++);
        await _plugin.show(
          id: id,
          title: _nameOf(nostrPubKey),
          body: unreadCount > 1 ? '$unreadCount new messages' : 'New message',
          payload: '$id',
          notificationDetails: const NotificationDetails(
            android: AndroidNotificationDetails(
              'messages',
              'Messages',
              channelDescription: 'New messages from your contacts',
              importance: Importance.high,
              priority: Priority.high,
              category: AndroidNotificationCategory.message,
              visibility: NotificationVisibility.private,
            ),
            iOS: DarwinNotificationDetails(),
            macOS: DarwinNotificationDetails(),
            linux: LinuxNotificationDetails(),
            windows: WindowsNotificationDetails(),
          ),
        );
      });

  /// Shows the permanent notification that Android requires while the app stays
  /// connected in the background.
  Future<void> showConnected() => _enqueue(() async {
    if (!_isStarted) return;
    await _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >()
        ?.startForegroundService(
          id: _connectedId,
          title: 'MNDO is connected',
          body: 'Waiting for new messages',
          notificationDetails: const AndroidNotificationDetails(
            'connection',
            'Background connection',
            channelDescription: 'Shown while MNDO stays connected',
            importance: Importance.low,
            priority: Priority.low,
            channelShowBadge: false,
            showWhen: false,
          ),
          // Restarting without the app would show this but receive nothing
          startType: AndroidServiceStartType.startNotSticky,
          foregroundServiceTypes: {
            AndroidServiceForegroundType.foregroundServiceTypeSpecialUse,
          },
        );
  });

  Future<void> hideConnected() => _enqueue(() async {
    await _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >()
        ?.stopForegroundService();
  });

  Future<void> clearChat(String nostrPubKey) => _enqueue(() async {
    final id = _idByChat.remove(nostrPubKey);
    if (id != null) await _plugin.cancel(id: id);
  });

  Future<void> clearAll() => _enqueue(() async {
    _idByChat.clear();
    if (_isStarted) await _plugin.cancelAll();
  });

  void _handleTap(NotificationResponse response) {
    final id = int.tryParse(response.payload ?? '');
    for (final MapEntry(key: chat, value: chatId) in _idByChat.entries) {
      if (chatId == id) return _onOpenChat(chat);
    }
  }

  Future<void> _enqueue(Future<void> Function() action) =>
      _queue = _queue.then((_) async {
        try {
          await action();
        } catch (e) {
          AppLogger.warning('[NOTIFICATIONS] $e');
        }
      });
}
