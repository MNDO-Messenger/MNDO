import 'dart:convert';
import 'dart:io';
import 'dart:math' as dart_math;

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite3_raw;

import '../../services/app_logger.dart';
import 'connection_exceptions.dart';

export 'connection_exceptions.dart';

/// Verifies that SQLCipher or SQLite3MultipleCiphers is loaded and applies the encryption key.
/// Throws [UnsupportedError] if encryption is unavailable to prevent silent plaintext fallback.
void setupDatabaseEncryption(dynamic rawDb, String encryptionKey) {
  // Step 1: Mandatory Cipher Verification
  // Detect either SQLCipher (PRAGMA cipher_version;) or SQLite3MultipleCiphers (SELECT sqlite3mc_version(); or PRAGMA cipher;)
  String? detectedEngine;

  // Check SQLCipher PRAGMA cipher_version first
  try {
    final versionRows = rawDb.select('PRAGMA cipher_version;');
    if (versionRows is Iterable && versionRows.isNotEmpty) {
      final firstRow = versionRows.first;
      if (firstRow != null && firstRow.values.isNotEmpty) {
        final val = firstRow.values.first?.toString().trim();
        if (val != null && val.isNotEmpty) {
          detectedEngine = 'SQLCipher v$val';
        }
      }
    }
  } catch (_) {}

  // If not SQLCipher, check SQLite3MultipleCiphers (built into sqlite3 via build hooks)
  if (detectedEngine == null) {
    try {
      final mcRows = rawDb.select('SELECT sqlite3mc_version();');
      if (mcRows is Iterable && mcRows.isNotEmpty) {
        final firstRow = mcRows.first;
        if (firstRow != null && firstRow.values.isNotEmpty) {
          final val = firstRow.values.first?.toString().trim();
          if (val != null && val.isNotEmpty) {
            detectedEngine = val;
          }
        }
      }
    } catch (_) {}
  }

  // Fallback check for SQLite3MC active cipher pragma
  if (detectedEngine == null) {
    try {
      final cipherRows = rawDb.select('PRAGMA cipher;');
      if (cipherRows is Iterable && cipherRows.isNotEmpty) {
        final firstRow = cipherRows.first;
        if (firstRow != null && firstRow.values.isNotEmpty) {
          final val = firstRow.values.first?.toString().trim();
          if (val != null && val.isNotEmpty) {
            detectedEngine = 'SQLite3MC ($val)';
          }
        }
      }
    } catch (_) {}
  }

  if (detectedEngine == null) {
    throw UnsupportedError(
      'FATAL: SQLCipher / SQLite3MC is not available in the runtime environment! '
      'Aborting database open to prevent writing unencrypted data to disk.',
    );
  }

  AppLogger.debug('Database encryption verified active ($detectedEngine)');

  // Step 2: Apply the encryption key BEFORE any data or table creation
  final escapedKey = encryptionKey.replaceAll("'", "''");
  rawDb.execute("PRAGMA key = '$escapedKey';");

  // Step 3: Apply memory security and performance pragmas
  try {
    rawDb.execute('PRAGMA cipher_memory_security = ON;');
  } catch (_) {}
  try {
    rawDb.execute('PRAGMA journal_mode = WAL;');
    rawDb.execute('PRAGMA synchronous = NORMAL;');
  } catch (_) {}
}

/// Checks if an existing database file is an unencrypted legacy SQLite database (synchronous).
/// All unencrypted SQLite databases begin with the 16-byte magic ASCII header:
/// "SQLite format 3\000" (83, 81, 76, 105, 116, 101, 32, 102, 111, 114, 109, 97, 116, 32, 51, 0).
bool isLegacyPlaintextDatabaseSync(File file) {
  if (!file.existsSync() || file.lengthSync() < 16) return false;
  try {
    final raf = file.openSync(mode: FileMode.read);
    final headerBytes = raf.readSync(16);
    raf.closeSync();
    const expected = [
      83,
      81,
      76,
      105,
      116,
      101,
      32,
      102,
      111,
      114,
      109,
      97,
      116,
      32,
      51,
      0,
    ];
    if (headerBytes.length < 16) return false;
    for (int i = 0; i < 16; i++) {
      if (headerBytes[i] != expected[i]) return false;
    }
    return true;
  } catch (_) {
    return false;
  }
}

/// Checks if an existing database file is an unencrypted legacy SQLite database.
Future<bool> isLegacyPlaintextDatabase(File file) async {
  return isLegacyPlaintextDatabaseSync(file);
}

/// Automatically migrates an unencrypted legacy database to an encrypted SQLite3MC database
/// using an ATTACH + copy procedure, preserving all existing tables, rows, views, standalone
/// indexes, triggers, auto-increment sequences, and cryptographic keys (BUG 1D).
/// Upon positive cryptographic verification of the encrypted destination, the unencrypted source
/// files are immediately and permanently deleted to ensure no plaintext copies remain at rest.
/// This function is strictly FAIL-CLOSED: any failure rethrows to halt initialization and avoid leakage.
Future<void> migratePlaintextDatabaseToEncrypted(
  File file,
  String encryptionKey,
) async {
  AppLogger.info(
    '[DATABASE] Legacy plaintext database detected at ${file.path}. Migrating to encrypted SQLite3MC format...',
  );
  final tempEncryptedFile = File(
    '${file.path}.migrating_${DateTime.now().millisecondsSinceEpoch}',
  );
  final backupSourceFile = File('${file.path}.migration_source_backup');
  if (tempEncryptedFile.existsSync()) {
    try {
      tempEncryptedFile.deleteSync();
    } catch (_) {}
  }
  if (backupSourceFile.existsSync()) {
    try {
      backupSourceFile.deleteSync();
    } catch (_) {}
  }

  sqlite3_raw.Database? plainDb;
  try {
    plainDb = sqlite3_raw.sqlite3.open(file.path);
    try {
      plainDb.execute('PRAGMA wal_checkpoint(TRUNCATE);');
    } catch (_) {}

    final escapedKey = encryptionKey.replaceAll("'", "''");
    plainDb.execute(
      "ATTACH DATABASE '${tempEncryptedFile.path.replaceAll("'", "''")}' AS enc KEY '$escapedKey';",
    );

    // 1. Copy Tables and Data
    final tables = plainDb.select(
      "SELECT name, sql FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%';",
    );
    final originalTableCount = tables.length;
    for (final row in tables) {
      final name = row['name'] as String;
      final sql = row['sql'] as String;
      plainDb.execute(sql.replaceFirst('CREATE TABLE ', 'CREATE TABLE enc.'));
      plainDb.execute('INSERT INTO enc.$name SELECT * FROM main.$name;');
    }

    // 2. Preserve Auto-Increment sequences if present
    try {
      final hasSeq = plainDb.select(
        "SELECT count(*) as c FROM sqlite_master WHERE type='table' AND name='sqlite_sequence';",
      );
      if (hasSeq.isNotEmpty && (hasSeq.first['c'] as int) > 0) {
        plainDb.execute(
          'INSERT OR REPLACE INTO enc.sqlite_sequence SELECT * FROM main.sqlite_sequence;',
        );
      }
    } catch (_) {}

    // 3. Extract Views, Standalone Indexes, and Triggers to recreate natively on destination (BUG 1D)
    final views = plainDb.select(
      "SELECT name, sql FROM sqlite_master WHERE type='view' AND name NOT LIKE 'sqlite_%';",
    );
    final indexes = plainDb.select(
      "SELECT name, sql FROM sqlite_master WHERE type='index' AND sql IS NOT NULL AND name NOT LIKE 'sqlite_%';",
    );
    final triggers = plainDb.select(
      "SELECT name, sql FROM sqlite_master WHERE type='trigger' AND sql IS NOT NULL AND name NOT LIKE 'sqlite_%';",
    );

    plainDb.execute("DETACH DATABASE enc;");
    plainDb.close();
    plainDb = null;

    // Step 1: Verification-First Protocol & Secondary Schema Recreation
    // Independently open the newly encrypted database with the encryption key to verify its integrity
    sqlite3_raw.Database? verifyDb;
    try {
      verifyDb = sqlite3_raw.sqlite3.open(tempEncryptedFile.path);
      verifyDb.execute("PRAGMA key = '$escapedKey';");

      // Recreate views natively
      for (final row in views) {
        final sql = row['sql'] as String?;
        if (sql != null && sql.trim().isNotEmpty) {
          verifyDb.execute(sql);
        }
      }

      // Recreate standalone indexes natively
      for (final row in indexes) {
        final sql = row['sql'] as String?;
        if (sql != null && sql.trim().isNotEmpty) {
          verifyDb.execute(sql);
        }
      }

      // Recreate triggers natively
      for (final row in triggers) {
        final sql = row['sql'] as String?;
        if (sql != null && sql.trim().isNotEmpty) {
          verifyDb.execute(sql);
        }
      }

      final verifyTables = verifyDb.select(
        "SELECT count(*) as c FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%';",
      );
      final encryptedTableCount = verifyTables.first['c'] as int;
      if (originalTableCount > 0 && encryptedTableCount < originalTableCount) {
        throw StateError(
          'Encrypted database verification failed: expected $originalTableCount tables, found $encryptedTableCount',
        );
      }
      verifyDb.close();
      verifyDb = null;
    } catch (verifyErr) {
      if (verifyDb != null) {
        try {
          verifyDb.close();
        } catch (_) {}
      }
      throw StateError('Encrypted database verification failed: $verifyErr');
    }

    // Step 2: Atomic Replacement Protocol with Source Preservation
    // Move original plaintext database to temporary backup location BEFORE touching destination
    file.renameSync(backupSourceFile.path);

    try {
      // Step 3: Move verified encrypted database into place
      tempEncryptedFile.renameSync(file.path);

      // Step 4: Verify that the newly installed database can be opened at its final location
      verifyDb = sqlite3_raw.sqlite3.open(file.path);
      verifyDb.execute("PRAGMA key = '$escapedKey';");
      verifyDb.select('SELECT count(*) FROM sqlite_master;');
      verifyDb.close();
      verifyDb = null;

      // Step 5: Only after successful verification at destination, permanently delete the unencrypted source backup
      if (backupSourceFile.existsSync()) {
        backupSourceFile.deleteSync();
      }
      final walFile = File('${file.path}-wal');
      if (walFile.existsSync()) {
        try {
          walFile.deleteSync();
        } catch (_) {}
      }
      final shmFile = File('${file.path}-shm');
      if (shmFile.existsSync()) {
        try {
          shmFile.deleteSync();
        } catch (_) {}
      }
      AppLogger.info(
        '[DATABASE] Plaintext database migrated to encrypted database successfully and plaintext source securely deleted.',
      );
    } catch (installErr) {
      // Rollback: Restore original source database from backup if installation or final verification failed
      AppLogger.error(
        '[DATABASE] Replacement failed; rolling back to original plaintext database: $installErr',
      );
      if (file.existsSync()) {
        try {
          file.deleteSync();
        } catch (_) {}
      }
      if (backupSourceFile.existsSync()) {
        backupSourceFile.renameSync(file.path);
      }
      rethrow;
    }
  } catch (e, st) {
    if (plainDb != null) {
      try {
        plainDb.close();
      } catch (_) {}
      plainDb = null;
    }
    AppLogger.error(
      '[DATABASE] Error migrating legacy plaintext database: $e',
      e,
      st,
    );
    if (tempEncryptedFile.existsSync()) {
      try {
        tempEncryptedFile.deleteSync();
      } catch (_) {}
    }
    // Fail-Closed: Never silently swallow migration failures or allow plaintext DB to fall through to recovery
    throw StateError('Plaintext database migration failed: $e');
  }
}

/// Inspects the database directory for interrupted migration artifacts (e.g. from an app crash or kill)
/// and safely recovers the database before normal startup proceeds.
/// Throws [DatabaseRecoveryFailedException] if artifacts exist but cannot be safely recovered (BUG 1A).
void recoverInterruptedMigration(File file, String? encryptionKey) {
  final parentDir = file.parent;
  if (!parentDir.existsSync()) return;

  final backupSourceFile = File('${file.path}.migration_source_backup');
  final dbExists = file.existsSync() && file.lengthSync() > 0;
  final baseName = p.basename(file.path);

  // If primary database exists, verify it and clean up any orphaned completed backup (BUG 1C)
  if (dbExists) {
    if (encryptionKey != null && encryptionKey.isNotEmpty) {
      sqlite3_raw.Database? testDb;
      bool isEncryptedValid = false;
      try {
        testDb = sqlite3_raw.sqlite3.open(file.path);
        final escapedKey = encryptionKey.replaceAll("'", "''");
        testDb.execute("PRAGMA key = '$escapedKey';");
        testDb.select('SELECT count(*) FROM sqlite_master;');
        isEncryptedValid = true;
      } catch (_) {
        isEncryptedValid = false;
      } finally {
        if (testDb != null) {
          try {
            testDb.close();
          } catch (_) {}
        }
      }

      // BUG 1C: If primary encrypted DB is verified and complete, clean up obsolete plaintext backup
      if (isEncryptedValid && backupSourceFile.existsSync()) {
        try {
          backupSourceFile.deleteSync();
          AppLogger.info(
            '[DATABASE] Sanitized completed migration source backup.',
          );
        } catch (e) {
          AppLogger.warning(
            '[DATABASE] Could not delete migration source backup: $e',
          );
        }
      }
    }
    return;
  }

  // If we reach here, dbExists == false (main database does not exist on disk)
  // Check if any migration artifacts exist!
  bool hasMigrationArtifacts = false;
  File? stagedToRecover;
  final entities = parentDir.listSync();
  for (final entity in entities) {
    if (entity is File) {
      final name = p.basename(entity.path);
      if (name.startsWith('$baseName.migrating_') && entity.lengthSync() > 0) {
        hasMigrationArtifacts = true;
        stagedToRecover = entity;
      }
    }
  }

  if (backupSourceFile.existsSync() && backupSourceFile.lengthSync() > 0) {
    hasMigrationArtifacts = true;
  }

  if (!hasMigrationArtifacts) {
    // Genuinely clean state: no main db, no backup, no staged migration files
    return;
  }

  // Case 1: Check staged encrypted file first
  if (stagedToRecover != null &&
      encryptionKey != null &&
      encryptionKey.isNotEmpty) {
    sqlite3_raw.Database? testDb;
    try {
      testDb = sqlite3_raw.sqlite3.open(stagedToRecover.path);
      final escapedKey = encryptionKey.replaceAll("'", "''");
      testDb.execute("PRAGMA key = '$escapedKey';");
      final tables = testDb.select(
        "SELECT count(*) as c FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%';",
      );
      final tableCount = tables.first['c'] as int;
      testDb.close();
      testDb = null;

      if (tableCount > 0) {
        AppLogger.warning(
          '[DATABASE] Recovering interrupted migration: promoting staged file ${stagedToRecover.path} to ${file.path}',
        );
        stagedToRecover.renameSync(file.path);
        if (backupSourceFile.existsSync()) {
          try {
            backupSourceFile.deleteSync();
          } catch (_) {}
        }
        return;
      }
    } catch (e) {
      if (testDb != null) {
        try {
          testDb.close();
        } catch (_) {}
      }
      AppLogger.error(
        '[DATABASE] Could not verify staged migration candidate: $e',
      );
    }
  }

  // Case 2: Source backup exists (fallback if staged was missing or corrupted)
  if (backupSourceFile.existsSync() && backupSourceFile.lengthSync() > 0) {
    try {
      AppLogger.warning(
        '[DATABASE] Recovering interrupted migration: restoring source backup to ${file.path}',
      );
      backupSourceFile.renameSync(file.path);
      if (stagedToRecover != null && stagedToRecover.existsSync()) {
        try {
          stagedToRecover.deleteSync();
        } catch (_) {}
      }
      return;
    } catch (e) {
      throw DatabaseRecoveryFailedException(
        'Failed to restore source backup ${backupSourceFile.path} to ${file.path}: $e. '
        'Startup blocked to prevent data loss.',
      );
    }
  }

  // BUG 1A: If migration artifacts exist but could NOT be safely recovered, BLOCK STARTUP!
  throw DatabaseRecoveryFailedException(
    'Interrupted migration artifacts found in ${parentDir.path}, but automatic recovery could not complete. '
    'Startup halted to protect recoverable database artifacts from being overwritten.',
  );
}

/// Cleans up any pre-existing plaintext backup files (.plain_bak), legacy corrupt dumps,
/// orphaned migration temporary files, or plaintext unrecoverable files left on the filesystem.
void cleanupResidualDatabaseFiles(File dbFile) {
  try {
    final parentDir = dbFile.parent;
    if (!parentDir.existsSync()) return;

    final baseName = p.basename(dbFile.path);
    final entities = parentDir.listSync();

    for (final entity in entities) {
      if (entity is File) {
        final name = p.basename(entity.path);
        // Clean up legacy plaintext backups, corrupt dumps, or aborted migration temps
        // Never delete .migrating_ files if the main db file does not exist, as it may be recoverable
        if (name.startsWith('$baseName.plain_bak') ||
            name.startsWith('$baseName.corrupt_') ||
            (name.startsWith('$baseName.migrating_') &&
                dbFile.existsSync() &&
                dbFile.lengthSync() > 0)) {
          try {
            entity.deleteSync();
            AppLogger.info(
              '[DATABASE] Sanitized residual plaintext/temporary file: ${entity.path}',
            );
          } catch (_) {}
        } else if (name.startsWith('$baseName.unrecoverable_')) {
          // If an unrecoverable dump contains an unencrypted SQLite plaintext header, purge it immediately
          if (isLegacyPlaintextDatabaseSync(entity)) {
            try {
              entity.deleteSync();
              AppLogger.info(
                '[DATABASE] Sanitized legacy plaintext unrecoverable file: ${entity.path}',
              );
            } catch (_) {}
          }
        }
      }
    }
  } catch (e) {
    AppLogger.warning(
      '[DATABASE] Note: Error during residual file cleanup: $e',
      e,
    );
  }
}

/// Verifies that an existing database file can be decrypted with [encryptionKey].
/// If the file is corrupt or key was lost/invalid (causing SQLITE_NOTADB code 26),
/// the unreadable file is backed up and an actionable exception is thrown.
/// IMPORTANT: This function will NEVER rename or preserve an unencrypted plaintext database.
void verifyOrRecoverEncryptedDatabase(File file, String encryptionKey) {
  if (!file.existsSync() || file.lengthSync() == 0) return;

  // Strict Anti-Plaintext Guard: Refuse to process an unencrypted plaintext database as an unrecoverable corrupted file.
  // Plaintext databases must never be renamed to .unrecoverable_* as that creates a plaintext leak at rest.
  if (isLegacyPlaintextDatabaseSync(file)) {
    throw StateError(
      'Plaintext database detected in encrypted recovery path for ${file.path}. '
      'Aborting to prevent unencrypted data retention.',
    );
  }

  sqlite3_raw.Database? testDb;
  try {
    testDb = sqlite3_raw.sqlite3.open(file.path);
    final escapedKey = encryptionKey.replaceAll("'", "''");
    testDb.execute("PRAGMA key = '$escapedKey';");
    testDb.select('SELECT count(*) FROM sqlite_master;');
    testDb.close();
    testDb = null;
  } catch (e) {
    if (testDb != null) {
      try {
        testDb.close();
      } catch (_) {}
      testDb = null;
    }
    AppLogger.error(
      '[DATABASE] Corrupt or unopenable database detected at ${file.path}: $e',
      e,
    );
    // Double-check: ensure file is NOT plaintext before backing up
    if (isLegacyPlaintextDatabaseSync(file)) {
      throw StateError(
        'Refusing to rename unencrypted database to .unrecoverable_*: ${file.path}',
      );
    }
    String preservedPath = file.path;
    try {
      final unrecoverableFile = File(
        '${file.path}.unrecoverable_${DateTime.now().millisecondsSinceEpoch}',
      );
      file.renameSync(unrecoverableFile.path);
      preservedPath = unrecoverableFile.path;
      final walFile = File('${file.path}-wal');
      if (walFile.existsSync()) {
        try {
          walFile.deleteSync();
        } catch (_) {}
      }
      final shmFile = File('${file.path}-shm');
      if (shmFile.existsSync()) {
        try {
          shmFile.deleteSync();
        } catch (_) {}
      }
      AppLogger.info(
        '[DATABASE] Preserved corrupt encrypted database as ${unrecoverableFile.path}.',
      );
    } catch (renameErr) {
      AppLogger.warning(
        '[DATABASE] Could not preserve corrupt database: $renameErr',
        renameErr,
      );
    }

    // Fail-Closed: Throw actionable exception to halt startup and prevent silent replacement with empty database
    throw DatabaseCorruptOrInvalidKeyException(
      'Database at ${file.path} cannot be decrypted or opened (error: $e). '
      'The previous database was preserved at $preservedPath. '
      'Startup halted to prevent creating an empty replacement database.',
    );
  }
}

LazyDatabase openDatabaseConnection() {
  return LazyDatabase(() async {
    final dbFolder = await getApplicationDocumentsDirectory();
    const instance = String.fromEnvironment('INSTANCE', defaultValue: '1');
    final file = File(p.join(dbFolder.path, 'aisat_connect_$instance.sqlite'));
    final dbExists = file.existsSync() && file.lengthSync() > 0;
    final parentDir = file.parent;
    final baseName = p.basename(file.path);

    // BUG 1B: Check for quarantined database files (.unrecoverable_*)
    File? quarantinedFile;
    if (parentDir.existsSync()) {
      for (final entity in parentDir.listSync()) {
        if (entity is File &&
            p.basename(entity.path).startsWith('$baseName.unrecoverable_') &&
            entity.lengthSync() > 0) {
          quarantinedFile = entity;
          break;
        }
      }
    }

    if (!dbExists && quarantinedFile != null) {
      // An existing database was quarantined. Do NOT silently treat this as a new installation!
      AppLogger.error(
        '[DATABASE] Found quarantined database at ${quarantinedFile.path}. Halting startup.',
      );
      throw DatabaseQuarantinedException(
        quarantinedFile.path,
        'An existing database was quarantined at ${quarantinedFile.path}. '
        'Startup halted to prevent creating a fresh empty database over an existing account. '
        'Manual recovery or explicit account reset is required.',
      );
    }

    const secureStorage = FlutterSecureStorage();
    String? encryptionKey = await secureStorage.read(
      key: 'db_encryption_key_$instance',
    );

    if (encryptionKey == null) {
      if (dbExists) {
        // Distinguish a genuinely new installation from an existing database with a missing key
        AppLogger.error(
          '[DATABASE] CRITICAL: Existing database found at ${file.path}, but encryption key is missing in secure storage!',
        );
        throw DatabaseKeyMissingException(
          'Existing encrypted database found at ${file.path}, but its encryption key could not be retrieved from secure storage. '
          'Aborting startup to prevent accidental data loss or silent account overwrite. Please verify keystore/keychain access or restore your account.',
        );
      }
      // Genuinely new installation: no existing database on disk. Generate a new secure key (32 bytes = 256 bits)
      final random = dart_math.Random.secure();
      final keyBytes = List<int>.generate(32, (i) => random.nextInt(256));
      encryptionKey = base64UrlEncode(keyBytes);
      await secureStorage.write(
        key: 'db_encryption_key_$instance',
        value: encryptionKey,
      );
    }

    // Step 0: Recover interrupted migration if app crashed during previous migration, then sanitize
    recoverInterruptedMigration(file, encryptionKey);
    cleanupResidualDatabaseFiles(file);

    // Step 1: Detect legacy unencrypted plaintext database and migrate it seamlessly
    if (await isLegacyPlaintextDatabase(file)) {
      await migratePlaintextDatabaseToEncrypted(file, encryptionKey);
      if (await isLegacyPlaintextDatabase(file)) {
        throw StateError(
          'Fatal: Legacy database is still unencrypted plaintext after migration: ${file.path}',
        );
      }
    }

    // Step 2: Pre-flight verify that the database can be decrypted with the active key
    verifyOrRecoverEncryptedDatabase(file, encryptionKey);

    return NativeDatabase.createInBackground(
      file,
      setup: (db) {
        setupDatabaseEncryption(db, encryptionKey!);
      },
    );
  });
}
