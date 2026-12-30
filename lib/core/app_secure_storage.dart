import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Shared system keychain settings.
///
/// The macOS data protection keychain only works in builds signed with an
/// Apple developer team, and otherwise every read and write fails. The login
/// keychain works in all builds. Changing this later needs a migration, because
/// existing keys would no longer be found.
const FlutterSecureStorage appSecureStorage = FlutterSecureStorage(
  mOptions: MacOsOptions(usesDataProtectionKeychain: false),
);
