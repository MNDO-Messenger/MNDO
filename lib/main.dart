import 'dart:async';
import 'dart:io';
import 'dart:math' show min;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:window_manager/window_manager.dart';
import 'package:video_player_win/video_player_win.dart';

import 'core/providers.dart';
import 'models/discover_user.dart';
import 'services/account_session.dart';
import 'services/nostr_relay_service.dart';
import 'services/notification_service.dart';
import 'services/voice_note_cache_manager.dart';
import 'services/media_cache_manager.dart';
import 'services/window_title_bar_service.dart';
import 'services/app_logger.dart';

import 'package:audioplayers/audioplayers.dart';

import 'ui/chat_screen.dart';
import 'ui/onboarding_screen.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (!kIsWeb && Platform.isWindows) {
    WindowsVideoPlayer.registerWith();
  }

  // Crash-safe sensitive media lifecycle: purge stale/expired media and voice note plaintext files on startup (F5)
  unawaited(VoiceNoteCacheManager().cleanupExpired());
  unawaited(MediaCacheManager().cleanupExpired());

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
        // Playback already uses the speaker. Setting defaultToSpeaker here is
        // invalid and made the whole audio setup fail.
        iOS: AudioContextIOS(category: AVAudioSessionCategory.playback),
      ),
    );
  } catch (_) {}

  if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
    await windowManager.ensureInitialized();
    WindowOptions windowOptions = const WindowOptions(
      size: Size(800, 600),
      center: true,
      backgroundColor: Color(0xFF171717),
      skipTaskbar: false,
      titleBarStyle: TitleBarStyle.normal,
    );
    windowManager.waitUntilReadyToShow(windowOptions, () async {
      await windowManager.setPreventClose(
        true,
      ); // We will intercept the close event!
      await windowManager.show();
      await windowManager.focus();
    });
  }

  runApp(const ProviderScope(child: AisatConnectApp()));
}

class AisatConnectApp extends ConsumerStatefulWidget {
  const AisatConnectApp({super.key});

  @override
  ConsumerState<AisatConnectApp> createState() => _AisatConnectAppState();
}

class _AisatConnectAppState extends ConsumerState<AisatConnectApp>
    with WidgetsBindingObserver, WindowListener {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      windowManager.addListener(this);
    }
    NostrRelayService().connectToRelays();
    NostrRelayService().initConnectionListeners();
    unawaited(
      NotificationService().start(
        nameOf: _contactName,
        onOpenChat: _openChatFromNotification,
      ),
    );

    // Automatically start listening for messages if already authenticated
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final auth = ref.read(authNotifierProvider);
      if (auth.isAuthenticated) {
        ref.read(chatNotifierProvider).startListeningForMessages();
        ref.read(discoverNotifierProvider).startDiscovery();

        final signal = ref.read(signalMessagingServiceProvider);
        if (signal != null) {
          signal.checkAndReplenishPreKeys(
            signalIdentityKeyPair: auth.signalIdentityKeyPair,
            signalRegistrationId: auth.signalRegistrationId,
            forceRebroadcast: true,
          );
          signal.startPeriodicReplenishment();
        }
      }
    });

    NostrRelayService().addOnReadyListener(() {
      final auth = ref.read(authNotifierProvider);
      if (auth.isAuthenticated) {
        final signal = ref.read(signalMessagingServiceProvider);
        if (signal != null) {
          signal.checkAndReplenishPreKeys(
            signalIdentityKeyPair: auth.signalIdentityKeyPair,
            signalRegistrationId: auth.signalRegistrationId,
            forceRebroadcast: true,
          );
        }
      }
    });
  }

  @override
  void dispose() {
    _windowStateDebounceTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      windowManager.removeListener(this);
    }
    super.dispose();
  }

  final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();

  /// The name shown in the chat list. Contacts who are hidden stay anonymous.
  String _contactName(String nostrPubKey) {
    final chatUser = _findChat(nostrPubKey);
    final discover = ref.read(discoverNotifierProvider);
    final known =
        (chatUser == null
            ? null
            : discover.findUserByMaster(chatUser.masterPubKeyHex)) ??
        discover.findUser(nostrPubKey);
    if (known != null && !known.isHidden) {
      if (known.displayName?.isNotEmpty ?? false) return known.displayName!;
      if (known.username.isNotEmpty) return known.username;
    }
    final id = chatUser?.masterPubKeyHex ?? nostrPubKey;
    return 'Ghost #${id.substring(0, min(4, id.length))}';
  }

  DiscoverUser? _findChat(String nostrPubKey) => ref
      .read(chatNotifierProvider)
      .activeChats
      .where((user) => user.nostrPubKeyHex == nostrPubKey)
      .firstOrNull;

  Future<void> _openChatFromNotification(String nostrPubKey) async {
    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      await windowManager.show(); // Also restores a minimized window
      await windowManager.focus();
    }
    if (!mounted || !ref.read(authNotifierProvider).isAuthenticated) return;
    final user = _findChat(nostrPubKey);
    final navigator = _navigatorKey.currentState;
    if (user == null || navigator == null) return;
    if (ref.read(chatNotifierProvider).activeChatUserId == nostrPubKey) return;

    navigator.popUntil((route) => route.isFirst);
    unawaited(
      navigator.push(
        MaterialPageRoute<void>(
          builder: (_) => ChatScreen(
            recipientMasterPubKey: user.masterPubKeyHex,
            recipientNostrPubKey: user.nostrPubKeyHex,
            recipientUsername: _contactName(nostrPubKey),
          ),
        ),
      ),
    );
  }

  @override
  void onWindowClose() async {
    // Instantly hide the window so the user thinks it closed immediately!
    await windowManager.hide();

    // Intercept the close event to broadcast our offline status before dying!
    if (mounted) {
      final auth = ref.read(authNotifierProvider);
      final discover = ref.read(discoverNotifierProvider);
      if (auth.isAuthenticated &&
          auth.masterPublicKeyHex != null &&
          discover.isAnnounced) {
        AppLogger.info(
          '[PRESENCE] OFFLINE Desktop window closing, broadcasting offline ping...',
        );
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        final sessionGen = AccountSession.currentGeneration;
        final sig = await auth.createDelegationSignature(
          NostrRelayService().publicHex,
          nowMs,
        );
        if (!AccountSession.isGenerationValid(sessionGen)) return;
        try {
          await NostrRelayService()
              .broadcastPing(
                auth.masterPublicKeyHex!,
                sessionGen: sessionGen,
                isOnline: false,
                isHidden: !discover.isAnnounced,
                masterSig: sig,
                timestampMs: nowMs,
              )
              .timeout(const Duration(seconds: 4));
        } catch (_) {}
      }
    }
    NostrRelayService().disposeSubscriptions();
    await windowManager.destroy(); // Now kill the process completely!
  }

  bool _isDesktopMinimized = false;
  Timer? _windowStateDebounceTimer;

  void _handleDesktopMinimized() {
    if (_isDesktopMinimized) return;
    _isDesktopMinimized = true;
    // Mark app as unfocused so incoming messages get 'delivered' not 'read'
    ref.read(chatNotifierProvider).isAppFocused = false;
    // Stop heartbeat IMMEDIATELY so no online ping races with the debounced offline broadcast
    ref.read(discoverNotifierProvider).stopHeartbeatOnly();
    _windowStateDebounceTimer?.cancel();
    _windowStateDebounceTimer = Timer(
      const Duration(milliseconds: 300),
      () async {
        if (!_isDesktopMinimized || !mounted) return;
        AppLogger.debug(
          'Desktop window minimized (debounced), broadcasting offline ping...',
        );
        final discover = ref.read(discoverNotifierProvider);
        if (discover.isAnnounced) {
          await discover.sendDirectOfflinePing();
        }
      },
    );
  }

  void _handleDesktopRestored() {
    _isDesktopMinimized = false;
    // Mark app as focused and upgrade any pending 'delivered' messages to 'read'
    final chatProvider = ref.read(chatNotifierProvider);
    chatProvider.isAppFocused = true;
    if (chatProvider.activeChatUserId != null) {
      chatProvider.markChatAsRead(chatProvider.activeChatUserId!);
    }
    _windowStateDebounceTimer?.cancel();
    _windowStateDebounceTimer = Timer(
      const Duration(milliseconds: 300),
      () async {
        if (_isDesktopMinimized || !mounted) return;
        AppLogger.debug(
          'Desktop window restored, checking relays and broadcasting online...',
        );
        final discover = ref.read(discoverNotifierProvider);

        await NostrRelayService().connectToRelays();
        if (mounted) {
          ref.read(chatNotifierProvider).startListeningForMessages();
          discover.startDiscovery();
          if (discover.isAnnounced) {
            await discover.sendDirectOnlinePing();
          }
        }
      },
    );
  }

  @override
  void onWindowMinimize() {
    AppLogger.debug('onWindowMinimize triggered');
    _handleDesktopMinimized();
  }

  void onWindowMinimized() {
    AppLogger.debug('onWindowMinimized triggered');
    _handleDesktopMinimized();
  }

  @override
  void onWindowRestore() {
    AppLogger.debug('onWindowRestore triggered');
    _handleDesktopRestored();
  }

  void onWindowRestored() {
    AppLogger.debug('onWindowRestored triggered');
    _handleDesktopRestored();
  }

  @override
  void onWindowMaximize() {
    AppLogger.debug('onWindowMaximize triggered');
    if (_isDesktopMinimized) {
      _handleDesktopRestored();
    }
  }

  @override
  void onWindowFocus() async {
    AppLogger.debug('onWindowFocus triggered');
    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      final isMin = await windowManager.isMinimized();
      if (!isMin) {
        final chatProvider = ref.read(chatNotifierProvider);
        chatProvider.isAppFocused = true;
        if (chatProvider.activeChatUserId != null) {
          chatProvider.markChatAsRead(chatProvider.activeChatUserId!);
        }
        final discover = ref.read(discoverNotifierProvider);
        if (_isDesktopMinimized || !discover.isHeartbeatActive) {
          _handleDesktopRestored();
        }
      }
    }
  }

  @override
  void onWindowBlur() {
    AppLogger.debug('onWindowBlur triggered');
    // Window lost focus (Alt-Tab, clicked another app) — user is still "online"
    // but should NOT get blue ticks for incoming messages while not looking.
    ref.read(chatNotifierProvider).isAppFocused = false;
  }

  @override
  void onWindowEvent(String eventName) async {
    AppLogger.debug('Window event received: $eventName');
    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      if (eventName == 'minimize') {
        _handleDesktopMinimized();
      } else if (eventName == 'restore' ||
          eventName == 'unmaximize' ||
          eventName == 'show' ||
          eventName == 'focus' ||
          eventName == 'maximize') {
        final isMin = await windowManager.isMinimized();
        if (!isMin) {
          final discover = ref.read(discoverNotifierProvider);
          if (_isDesktopMinimized || !discover.isHeartbeatActive) {
            _handleDesktopRestored();
          }
        }
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      if (state == AppLifecycleState.resumed) {
        windowManager.isMinimized().then((isMin) {
          if (!isMin) {
            final discover = ref.read(discoverNotifierProvider);
            if (_isDesktopMinimized || !discover.isHeartbeatActive) {
              _handleDesktopRestored();
            }
          }
        });
      }
      // On desktop, window minimization is handled strictly by WindowListener
      // and windowManager.isMinimized(). Flutter's AppLifecycleState.hidden/inactive
      // occurs whenever the window loses focus, which must NEVER flip presence!
      return;
    }

    if (state == AppLifecycleState.resumed) {
      AppLogger.info('App resumed. Checking Nostr relays...');
      // Mark app as focused and upgrade any pending 'delivered' messages to 'read'
      final chatProvider = ref.read(chatNotifierProvider);
      chatProvider.isAppFocused = true;
      if (chatProvider.activeChatUserId != null) {
        chatProvider.markChatAsRead(chatProvider.activeChatUserId!);
      }
      NostrRelayService().connectToRelays().then((_) {
        if (mounted) {
          ref.read(chatNotifierProvider).startListeningForMessages();
          ref.read(discoverNotifierProvider).startDiscovery();
        }
      });
    } else if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached ||
        state == AppLifecycleState.hidden) {
      AppLogger.info('App inactive, backgrounded or hidden.');
      // Mark app as unfocused so incoming messages get 'delivered' not 'read'
      ref.read(chatNotifierProvider).isAppFocused = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final themeProvider = ref.watch(themeNotifierProvider);
    final brightness =
        MediaQuery.maybePlatformBrightnessOf(context) ?? Brightness.dark;
    final isDark =
        themeProvider.themeMode == ThemeMode.dark ||
        (themeProvider.themeMode == ThemeMode.system &&
            brightness == Brightness.dark);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      WindowTitleBarService.setTitleBarColor(isDark: isDark);
    });

    return MaterialApp(
      navigatorKey: _navigatorKey,
      debugShowCheckedModeBanner: false,
      title: 'MNDO',
      themeMode: themeProvider.themeMode,
      theme: ThemeData(
        useMaterial3: true,
        brightness: Brightness.light,
        scaffoldBackgroundColor: const Color(0xFFFDFDFD),
        colorScheme: const ColorScheme.light(
          primary: Color(0xFF6366F1), // Electric Indigo
          secondary: Color(0xFF818CF8),
          surface: Color(0xFFF4F4F5), // Slightly lighter than background
          error: Color(0xFFEF4444),
        ),
        textTheme: GoogleFonts.interTextTheme(ThemeData.light().textTheme),
        appBarTheme: const AppBarTheme(
          backgroundColor: Colors.transparent,
          elevation: 0,
          centerTitle: true,
          scrolledUnderElevation:
              0, // Disable material 3 scroll elevation color change
        ),
        cardTheme: const CardThemeData(
          color: Color(0xFFF4F4F5),
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.all(Radius.circular(16)),
            side: BorderSide(color: Color(0xFFE4E4E7), width: 1),
          ),
        ),
        inputDecorationTheme: InputDecorationTheme(
          filled: true,
          fillColor: const Color(0xFFF4F4F5),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: const BorderSide(color: Color(0xFFE4E4E7)),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: const BorderSide(color: Color(0xFFE4E4E7)),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: const BorderSide(color: Color(0xFF6366F1), width: 2),
          ),
        ),
        elevatedButtonTheme: ElevatedButtonThemeData(
          style: ElevatedButton.styleFrom(
            backgroundColor: const Color(0xFF6366F1),
            foregroundColor: Colors.white,
            elevation: 0,
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
            ),
          ),
        ),
      ),
      darkTheme: ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        scaffoldBackgroundColor: const Color(0xFF171717),
        colorScheme: const ColorScheme.dark(
          primary: Colors.white,
          onPrimary: Color(0xFF171717),
          secondary: Color(0xFFE5E5E5),
          onSecondary: Color(0xFF171717),
          surface: Color(0xFF212121),
          onSurface: Colors.white,
          error: Color(0xFFEF4444),
          outline: Color(0xFF2E2E2E),
          outlineVariant: Color(0xFF262626),
        ),
        textTheme: GoogleFonts.interTextTheme(ThemeData.dark().textTheme),
        appBarTheme: const AppBarTheme(
          backgroundColor: Colors.transparent,
          elevation: 0,
          centerTitle: true,
          scrolledUnderElevation: 0,
          foregroundColor: Colors.white,
        ),
        cardTheme: const CardThemeData(
          color: Color(0xFF212121),
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.all(Radius.circular(16)),
            side: BorderSide(color: Color(0xFF2E2E2E), width: 1),
          ),
        ),
        inputDecorationTheme: InputDecorationTheme(
          filled: true,
          fillColor: const Color(0xFF212121),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: const BorderSide(color: Color(0xFF2E2E2E)),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: const BorderSide(color: Color(0xFF2E2E2E)),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: const BorderSide(color: Colors.white, width: 2),
          ),
        ),
        elevatedButtonTheme: ElevatedButtonThemeData(
          style: ElevatedButton.styleFrom(
            backgroundColor: Colors.white,
            foregroundColor: const Color(0xFF171717),
            elevation: 0,
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
            ),
          ),
        ),
        floatingActionButtonTheme: const FloatingActionButtonThemeData(
          backgroundColor: Colors.white,
          foregroundColor: Color(0xFF171717),
        ),
      ),
      home: const OnboardingScreen(),
    );
  }
}
