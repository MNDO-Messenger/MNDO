import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:aisat_connect/services/background_connection_service.dart';
import 'package:aisat_connect/services/notification_service.dart';

class _FakeNotifications extends Fake implements NotificationService {
  bool isConnectedShown = false;

  @override
  Future<void> requestPermission() async {}

  @override
  Future<void> showConnected() async => isConnectedShown = true;

  @override
  Future<void> hideConnected() async => isConnectedShown = false;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('mndo/background');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<String> calls;
  late _FakeNotifications notifications;
  late BackgroundConnectionService service;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    calls = [];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add('${call.method} ${(call.arguments as Map?)?['keep'] ?? ''}');
      return null;
    });
    notifications = _FakeNotifications();
    service = BackgroundConnectionService.forTesting(notifications);
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('is off until the user turns it on', () async {
    await service.restore();
    expect(service.isEnabled.value, isFalse);
    expect(calls, isEmpty);
    expect(notifications.isConnectedShown, isFalse);
  });

  test('logging out stops it, and signing in starts it again', () async {
    await service.setEnabled(true);
    expect(calls, [
      'setKeepRunning true',
      'requestIgnoreBatteryOptimizations ',
    ]);
    expect(notifications.isConnectedShown, isTrue);

    await service.stop();
    expect(calls.last, 'setKeepRunning false');
    expect(notifications.isConnectedShown, isFalse);

    await service.restore();
    expect(calls.last, 'setKeepRunning true');
    expect(notifications.isConnectedShown, isTrue);
  });

  test('turning it off is remembered', () async {
    await service.setEnabled(true);
    await service.setEnabled(false);
    await service.restore();
    expect(service.isEnabled.value, isFalse);
    expect(notifications.isConnectedShown, isFalse);
  });

  test('Android declares the service it needs', () {
    final manifest = File('android/app/src/main/AndroidManifest.xml')
        .readAsStringSync();
    expect(manifest, contains('flutterlocalnotifications.ForegroundService'));
    expect(manifest, contains('foregroundServiceType="specialUse"'));
    expect(manifest, contains('FOREGROUND_SERVICE_SPECIAL_USE'));
  });
}
