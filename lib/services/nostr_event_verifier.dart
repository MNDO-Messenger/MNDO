import 'dart:async';
import 'dart:isolate';

import 'package:dart_nostr/dart_nostr.dart';

import 'app_logger.dart';

/// Checks that a relay-supplied event was really written by `event.pubkey`.
///
/// The library's `isVerified()` only checks the signature over the claimed id,
/// so the id is recomputed here as well. Otherwise a relay could attach a valid
/// id and signature from one event to completely different content.
bool isAuthenticNostrEvent(NostrEvent event) {
  try {
    final id = event.id;
    final sig = event.sig;
    final kind = event.kind;
    final content = event.content;
    final createdAt = event.createdAt;
    if (id == null ||
        sig == null ||
        kind == null ||
        content == null ||
        createdAt == null) {
      return false;
    }
    final expectedId = NostrEvent.getEventId(
      kind: kind,
      content: content,
      createdAt: createdAt,
      tags: event.tags ?? const [],
      pubkey: event.pubkey,
    );
    if (expectedId != id) return false;
    return NostrKeyPairs.verify(event.pubkey, id, sig);
  } catch (_) {
    return false;
  }
}

List<bool> _verifyBatch(List<NostrEvent> events) =>
    events.map(isAuthenticNostrEvent).toList();

Future<List<bool>> _verifyInBackground(List<NostrEvent> events) =>
    Isolate.run(() => _verifyBatch(events));

/// Verifies events off the UI thread and delivers the authentic ones in the
/// order they arrived. Events that arrive while a batch is running are checked
/// together in the next batch.
class NostrEventVerificationQueue {
  NostrEventVerificationQueue(this._onVerified);

  static const int _maxBatchSize = 64;

  final void Function(NostrEvent event) _onVerified;
  final List<NostrEvent> _pending = [];
  bool _isDraining = false;

  void add(NostrEvent event) {
    _pending.add(event);
    if (!_isDraining) unawaited(_drain());
  }

  Future<void> _drain() async {
    _isDraining = true;
    try {
      while (_pending.isNotEmpty) {
        final count = _pending.length < _maxBatchSize
            ? _pending.length
            : _maxBatchSize;
        final batch = _pending.sublist(0, count);
        _pending.removeRange(0, count);

        List<bool> results;
        try {
          results = await _verifyInBackground(batch);
        } catch (_) {
          // Isolate unavailable: check here instead of skipping the check.
          results = _verifyBatch(batch);
        }

        for (var i = 0; i < batch.length; i++) {
          if (!results[i]) {
            AppLogger.warning(
              '[NOSTR] Dropping kind ${batch[i].kind} event with an invalid id or signature',
            );
            continue;
          }
          try {
            _onVerified(batch[i]);
          } catch (e) {
            AppLogger.warning('[NOSTR] Event handler failed: $e');
          }
        }
      }
    } finally {
      _isDraining = false;
    }
  }
}
