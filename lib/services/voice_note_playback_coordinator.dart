import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';

/// Contract for any audio client (e.g. voice note bubble) managed by the coordinator.
abstract class VoiceNotePlaybackClient {
  /// Pauses the audio player and updates UI state to non-playing (showing play/resume icon).
  Future<void> pausePlayback();
}

/// Global coordinator ensuring only ONE voice note plays across the application at any time.
/// When a voice note requests playback, any currently active voice note is cleanly paused,
/// its player stream halted, and its UI updated so its icon reflects the paused state.
class VoiceNotePlaybackCoordinator {
  VoiceNotePlaybackCoordinator._();
  static final VoiceNotePlaybackCoordinator instance =
      VoiceNotePlaybackCoordinator._();

  Future<void>? _audioSetup;
  Future<void> _configureAudio() async {
    // Configure AudioPlayer to output to loudspeaker / media stream by default
    try {
      await AudioPlayer.global.setAudioContext(
        AudioContext(
          android: const AudioContextAndroid(
            isSpeakerphoneOn: true,
            stayAwake: true,
            contentType: AndroidContentType.music,
            usageType: AndroidUsageType.media,
            audioFocus: AndroidAudioFocus.gain,
          ),
          iOS: AudioContextIOS(
            category: AVAudioSessionCategory.playback,
            options: const {AVAudioSessionOptions.defaultToSpeaker},
          ),
        ),
      );
    } catch (_) {}
  }

  VoiceNotePlaybackClient? _activeClient;

  /// Returns the currently active playing client, if any.
  VoiceNotePlaybackClient? get activeClient => _activeClient;

  /// Requests playback for [client]. Any previously playing client will be paused cleanly.
  Future<void> requestPlayback(VoiceNotePlaybackClient client) async {
    await (_audioSetup ??= _configureAudio());
    final prev = _activeClient;
    _activeClient = client;
    if (prev != null && prev != client) {
      try {
        await prev.pausePlayback();
      } catch (e) {
        debugPrint(
          'VoiceNotePlaybackCoordinator: error pausing previous voice note: $e',
        );
      }
    }
  }

  /// Informs the coordinator that [client] has paused, completed, or been disposed.
  void stopIfActive(VoiceNotePlaybackClient client) {
    if (_activeClient == client) {
      _activeClient = null;
    }
  }

  /// Pauses any currently playing voice note across the entire app.
  Future<void> stopAll() async {
    await (_audioSetup ??= _configureAudio());
    final prev = _activeClient;
    _activeClient = null;
    if (prev != null) {
      try {
        await prev.pausePlayback();
      } catch (e) {
        debugPrint('VoiceNotePlaybackCoordinator: error in stopAll: $e');
      }
    }
  }

  @visibleForTesting
  void resetForTesting() {
    _activeClient = null;
  }
}
