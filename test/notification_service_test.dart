import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:aisat_connect/services/notification_service.dart';

class _FakePlugin extends Fake implements FlutterLocalNotificationsPlugin {
  final Map<int, (String?, String?, String?)> visible = {};
  DidReceiveNotificationResponseCallback? onTap;

  @override
  Future<bool?> initialize({
    required InitializationSettings settings,
    DidReceiveNotificationResponseCallback? onDidReceiveNotificationResponse,
    DidReceiveBackgroundNotificationResponseCallback?
    onDidReceiveBackgroundNotificationResponse,
  }) async {
    onTap = onDidReceiveNotificationResponse;
    return true;
  }

  @override
  Future<void> show({
    required int id,
    String? title,
    String? body,
    NotificationDetails? notificationDetails,
    String? payload,
  }) async => visible[id] = (title, body, payload);

  @override
  Future<void> cancel({required int id, String? tag}) async =>
      visible.remove(id);

  @override
  Future<void> cancelAll() async => visible.clear();
}

void main() {
  late _FakePlugin plugin;
  late NotificationService service;
  final opened = <String>[];

  setUp(() async {
    opened.clear();
    plugin = _FakePlugin();
    service = NotificationService.withPlugin(plugin);
    await service.start(nameOf: (key) => 'Name', onOpenChat: opened.add);
  });

  void tap(String? payload) => plugin.onTap!(
    NotificationResponse(
      notificationResponseType: NotificationResponseType.selectedNotification,
      payload: payload,
    ),
  );

  test('shows one notification per chat without private details', () async {
    await service.showMessage('alice-key', unreadCount: 1);
    await service.showMessage('alice-key', unreadCount: 2);
    await service.showMessage('bob-key', unreadCount: 1);

    expect(plugin.visible.values, [
      ('Name', '2 new messages', '1'),
      ('Name', 'New message', '2'),
    ]);
  });

  test('tapping opens the right chat', () async {
    await service.showMessage('alice-key', unreadCount: 1);
    await service.showMessage('bob-key', unreadCount: 1);
    tap('2');
    tap('99');
    tap(null);
    expect(opened, ['bob-key']);
  });

  test(
    'reading a chat right after a message removes its notification',
    () async {
      final shown = service.showMessage('alice-key', unreadCount: 1);
      await service.clearChat('alice-key');
      await shown;
      expect(plugin.visible, isEmpty);
    },
  );

  test('nothing happens before start', () async {
    final idle = NotificationService.withPlugin(plugin);
    await idle.showMessage('alice-key', unreadCount: 1);
    expect(plugin.visible, isEmpty);
  });
}
