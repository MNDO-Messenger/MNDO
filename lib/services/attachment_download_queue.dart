import 'dart:async';
import 'dart:collection';

import 'account_session.dart';

class AttachmentDownloadQueue {
  static final shared = AttachmentDownloadQueue();
  final _pending = Queue<Future<void> Function()>();
  final _requests = <Object, Future<String?>>{};
  int _active = 0;

  Future<String?> run(
    Object key,
    int generation,
    Future<String?> Function() download,
  ) {
    final existing = _requests[key];
    if (existing != null) return existing;
    final result = Completer<String?>();
    _requests[key] = result.future;
    _pending.add(() async {
      try {
        result.complete(
          AccountSession.isGenerationValid(generation)
              ? await download()
              : null,
        );
      } catch (error, stack) {
        result.completeError(error, stack);
      } finally {
        _requests.remove(key);
        _active--;
        _pump();
      }
    });
    _pump();
    return result.future;
  }

  void _pump() {
    while (_active < 3 && _pending.isNotEmpty) {
      _active++;
      unawaited(_pending.removeFirst()());
    }
  }
}
