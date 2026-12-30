import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app_logger.dart';
import 'notification_service.dart';

/// Optionally keeps MNDO connected on Android after it leaves the screen or is
/// swiped away, so that messages arrive without a push server.
class BackgroundConnectionService {
  BackgroundConnectionService._()
    : isSupported = !kIsWeb && Platform.isAndroid,
      _notifications = NotificationService();
  static final BackgroundConnectionService _instance =
      BackgroundConnectionService._();
  factory BackgroundConnectionService() => _instance;

  @visibleForTesting
  BackgroundConnectionService.forTesting(this._notifications)
    : isSupported = true;

  static const _prefKey = 'stay_connected_in_background';
  static const _channel = MethodChannel('mndo/background');

  final bool isSupported;
  final NotificationService _notifications;

  final ValueNotifier<bool> _isEnabled = ValueNotifier(false);
  ValueListenable<bool> get isEnabled => _isEnabled;

  /// Starts again after signing in, if the user turned this on before.
  Future<void> restore() async {
    if (!isSupported) return;
    final prefs = await SharedPreferences.getInstance();
    _isEnabled.value = prefs.getBool(_prefKey) ?? false;
    if (_isEnabled.value) await _start();
  }

  Future<void> setEnabled(bool enabled) async {
    if (!isSupported) return;
    _isEnabled.value = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefKey, enabled);
    if (!enabled) return stop();

    await _notifications.requestPermission();
    await _start();
    // Android otherwise cuts the connection when the phone is not used
    await _invoke('requestIgnoreBatteryOptimizations');
  }

  /// Stops without changing the setting, for example when logging out.
  Future<void> stop() async {
    if (!isSupported) return;
    await _invoke('setKeepRunning', {'keep': false});
    await _notifications.hideConnected();
  }

  Future<void> _start() async {
    await _invoke('setKeepRunning', {'keep': true});
    await _notifications.showConnected();
  }

  Future<void> _invoke(String method, [Map<String, Object?>? arguments]) async {
    try {
      await _channel.invokeMethod<void>(method, arguments);
    } catch (e) {
      AppLogger.warning('[BACKGROUND] $method failed: $e');
    }
  }
}
