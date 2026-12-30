import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/services.dart';

/// Copies secrets (such as the recovery phrase) and clears them shortly after.
class SensitiveClipboard {
  SensitiveClipboard._();

  static const Duration clearAfter = Duration(seconds: 60);
  static Timer? _clearTimer;

  static Future<void> copy(
    String secret, {
    Duration clearAfter = SensitiveClipboard.clearAfter,
  }) async {
    await Clipboard.setData(ClipboardData(text: secret));
    // Kept outside any widget so leaving the screen does not cancel it.
    _clearTimer?.cancel();
    _clearTimer = Timer(clearAfter, () => unawaited(_clearIfStill(secret)));
  }

  static Future<void> _clearIfStill(String secret) async {
    try {
      // Reading the clipboard on iOS shows a paste prompt, so clear directly.
      if (!Platform.isIOS) {
        final current = await Clipboard.getData(Clipboard.kTextPlain);
        final text = current?.text;
        // Null can mean "unreadable in the background", so still clear then.
        if (text != null && text != secret) return;
      }
      await Clipboard.setData(const ClipboardData(text: ''));
    } catch (_) {}
  }
}
