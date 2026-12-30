import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:aisat_connect/core/app_secure_storage.dart';
import 'package:aisat_connect/core/media_type_groups.dart';

void main() {
  test('every file picker filter is accepted by iOS', () {
    const groups = <XTypeGroup>[
      imagesAndVideosTypeGroup,
      videosTypeGroup,
      audioTypeGroup,
      documentsTypeGroup,
      mediaAndDocumentsTypeGroup,
    ];
    for (final group in groups) {
      expect(
        group.allowsAny || (group.uniformTypeIdentifiers?.isNotEmpty ?? false),
        isTrue,
        reason: '${group.label} would throw on iOS',
      );
    }
  });

  test('macOS builds may use the network, microphone and chosen files', () {
    for (final name in ['DebugProfile', 'Release']) {
      final content = File('macos/Runner/$name.entitlements')
          .readAsStringSync();
      for (final key in [
        'com.apple.security.app-sandbox',
        'com.apple.security.network.client',
        'com.apple.security.device.audio-input',
        'com.apple.security.files.user-selected.read-only',
      ]) {
        expect(
          RegExp('<key>${RegExp.escape(key)}</key>\\s*<true/>')
              .hasMatch(content),
          isTrue,
          reason: '$name is missing $key',
        );
      }
    }
  });

  test('permission texts exist for the hardware the app uses', () {
    final ios = File('ios/Runner/Info.plist').readAsStringSync();
    final macos = File('macos/Runner/Info.plist').readAsStringSync();
    expect(ios, contains('<key>NSCameraUsageDescription</key>'));
    expect(ios, contains('<key>NSMicrophoneUsageDescription</key>'));
    expect(ios, contains('<key>NSPhotoLibraryUsageDescription</key>'));
    expect(macos, contains('<key>NSMicrophoneUsageDescription</key>'));
  });

  test('macOS keys do not need a signed developer build', () {
    expect(
      appSecureStorage.mOptions.toMap()['usesDataProtectionKeychain'],
      'false',
    );
  });
}
