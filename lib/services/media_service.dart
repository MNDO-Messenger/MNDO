import 'dart:convert';
import 'dart:io';

import 'package:mime/mime.dart';
import 'package:path/path.dart' as p;

import '../models/media_payload.dart';
import 'storage_router.dart';
import 'media_cache_manager.dart';
import 'media_crypto.dart';
import 'account_session.dart';
import 'app_logger.dart';

class MediaService {
  MediaService._internal();
  static final MediaService _instance = MediaService._internal();
  factory MediaService() => _instance;

  final StorageRouter _router = StorageRouter();
  final MediaCacheManager _cacheManager = MediaCacheManager();

  /// Infers mediaType ('image', 'video', 'audio', 'document') from MIME type or file extension
  String inferMediaType(String filePath, [String? mimeType]) {
    final mime = mimeType ?? lookupMimeType(filePath) ?? '';
    if (mime.startsWith('image/')) return 'image';
    if (mime.startsWith('video/')) return 'video';
    if (mime.startsWith('audio/')) return 'audio';

    final ext = p.extension(filePath).toLowerCase();
    if (['.jpg', '.jpeg', '.png', '.webp', '.gif', '.bmp'].contains(ext)) {
      return 'image';
    }
    if (['.mp4', '.mkv', '.mov', '.avi', '.webm'].contains(ext)) return 'video';
    if (['.mp3', '.m4a', '.wav', '.aac', '.ogg', '.flac'].contains(ext)) {
      return 'audio';
    }
    return 'document';
  }

  /// Generates a tiny, compressed, low-res preview thumbnail (~1KB Base64) for instant rendering
  String? generateMicroThumbnail(String imagePath) {
    try {
      final file = File(imagePath);
      if (!file.existsSync()) return null;
      // Pre-check file size before reading into memory (BUG 9)
      if (file.lengthSync() > 20 * 1024 * 1024) return null;
      return createImagePreview(file.readAsBytesSync())?.thumbnail;
    } catch (_) {
      return null;
    }
  }

  /// Prepares and encrypts any media file using AES-256-GCM in constant memory.
  /// Generates a one-time 256-bit AES key, 96-bit nonce, 128-bit MAC tag,
  /// computes SHA-256 hash of ciphertext, creates MediaPayload, and caches local plaintext.
  Future<({MediaPayload payload, List<int> encryptedBytes})?>
  prepareAndEncryptMedia({
    required String localFilePath,
    String? customFileName,
    String? mediaType,
    int? sentAt,
    bool keepSource = true,
    String? caption,
  }) async {
    final sourceFile = File(localFilePath);
    if (!await sourceFile.exists()) return null;

    final fileName = customFileName ?? p.basename(localFilePath);
    final ext = p.extension(localFilePath);
    final mimeType =
        lookupMimeType(localFilePath) ?? 'application/octet-stream';
    final inferredType = mediaType ?? inferMediaType(localFilePath, mimeType);
    final fileSize = await sourceFile.length();

    // Enforce attachment size limits (FIX-07: 20MB image, 25MB audio, 100MB video/doc)
    final int maxAllowedBytes;
    switch (inferredType) {
      case 'image':
        maxAllowedBytes = 20 * 1024 * 1024;
        break;
      case 'audio':
        maxAllowedBytes = 25 * 1024 * 1024;
        break;
      case 'video':
      case 'document':
      default:
        maxAllowedBytes = 100 * 1024 * 1024;
        break;
    }
    if (fileSize > maxAllowedBytes) {
      AppLogger.warning(
        'Media file exceeds maximum size limit for $inferredType: $fileSize > $maxAllowedBytes bytes',
      );
      return null;
    }

    // 1-2. Encrypt with a one-time AES-256-GCM key, off the UI thread
    final encrypted = await encryptMediaFile(
      localFilePath,
      isImage: inferredType == 'image',
    );
    final fileHashHex = encrypted.fileHash;

    // 3. Register in local cache for immediate sender instant playback/viewing
    String effectivePath = localFilePath;
    try {
      final cachedPath = await _cacheManager.getCacheFilePathForHash(
        fileHashHex,
        ext: ext,
      );
      final cacheFile = File(cachedPath);
      if (!await cacheFile.exists()) {
        if (keepSource) {
          await sourceFile.copy(cachedPath);
        } else {
          await sourceFile.rename(cachedPath);
        }
      }
      if (await cacheFile.exists()) {
        effectivePath = cachedPath;
        await _cacheManager.registerFile(
          fileHash: fileHashHex,
          filePath: cachedPath,
        );
      }
    } catch (e) {
      AppLogger.warning('[MEDIA] Error caching local plaintext file: $e');
    }
    await _cacheManager.registerFile(
      fileHash: fileHashHex,
      filePath: effectivePath,
    );

    final primaryUrl = 'https://blossom.primal.net/$fileHashHex';

    final payload = MediaPayload(
      type: 'media',
      mediaType: inferredType,
      url: primaryUrl,
      key: base64Encode(encrypted.key),
      nonce: base64Encode(encrypted.nonce),
      mac: base64Encode(encrypted.mac),
      fileHash: fileHashHex,
      fileName: fileName,
      fileSize: fileSize,
      mimeType: mimeType,
      thumbnail: encrypted.preview?.thumbnail,
      width: encrypted.preview?.width,
      height: encrypted.preview?.height,
      sentAt: sentAt ?? DateTime.now().millisecondsSinceEpoch,
      localPath: effectivePath,
      caption: caption,
    );

    return (payload: payload, encryptedBytes: encrypted.cipherText);
  }

  /// Uploads encrypted ciphertext bytes to the fastest Blossom server via StorageRouter
  Future<String?> uploadEncryptedMedia(
    List<int> encryptedBytes,
    String fileHashHex, {
    int? sessionGen,
  }) async {
    return await _router.uploadEncryptedBlob(
      encryptedBytes,
      fileHashHex,
      sessionGen: sessionGen,
    );
  }

  /// Downloads encrypted blob, verifies SHA-256 digest, and decrypts with AES-256-GCM
  Future<String?> downloadAndDecryptMedia(
    MediaPayload payload, {
    int? sessionGen,
  }) async {
    // 1. Check if already in cache
    if (payload.fileHash.isNotEmpty) {
      final cached = _cacheManager.getCachedFilePath(payload.fileHash);
      if (cached != null && File(cached).existsSync()) {
        await _cacheManager.touch(payload.fileHash);
        return cached;
      }
      final asyncCached = await _cacheManager.findCachedFilePath(
        payload.fileHash,
      );
      if (asyncCached != null && File(asyncCached).existsSync()) {
        await _cacheManager.touch(payload.fileHash);
        return asyncCached;
      }
    }

    // 2. Check if local path is still valid
    if (payload.localPath != null && payload.localPath!.isNotEmpty) {
      final localFile = File(payload.localPath!);
      if (await localFile.exists() && (await localFile.length()) > 0) {
        await _cacheManager.registerFile(
          fileHash: payload.fileHash,
          filePath: payload.localPath!,
        );
        return payload.localPath;
      }
    }

    if (payload.url.isEmpty || payload.fileHash.isEmpty) {
      return null;
    }

    try {
      // 3. Download encrypted ciphertext from fastest Blossom mirror
      final encryptedBytes = await _router.downloadEncryptedBlob(
        payload.url,
        payload.fileHash,
        sessionGen: sessionGen,
      );

      if (encryptedBytes == null || encryptedBytes.isEmpty) {
        AppLogger.warning(
          '[MEDIA] Failed to download media blob for ${payload.fileName}',
        );
        return null;
      }

      if (sessionGen != null && !AccountSession.isGenerationValid(sessionGen)) {
        return null;
      }

      // 4-5. Verify the SHA-256 hash and decrypt, off the UI thread
      final decryptedBytes = await decryptMedia(
        encryptedBytes,
        fileHash: payload.fileHash,
        key: base64Decode(payload.key),
        nonce: base64Decode(payload.nonce),
        mac: base64Decode(payload.mac),
      );
      if (decryptedBytes == null) {
        AppLogger.warning(
          '[MEDIA] SHA-256 hash mismatch! Expected: ${payload.fileHash}',
        );
        return null;
      }

      if (sessionGen != null && !AccountSession.isGenerationValid(sessionGen)) {
        return null;
      }

      // 6. Write decrypted plaintext to cache
      final ext = p.extension(payload.fileName).isNotEmpty
          ? p.extension(payload.fileName)
          : (payload.isImage ? '.jpg' : (payload.isVideo ? '.mp4' : ''));
      final targetPath = await _cacheManager.getCacheFilePathForHash(
        payload.fileHash,
        ext: ext,
      );
      final outFile = File(targetPath);
      await outFile.writeAsBytes(decryptedBytes, flush: true);

      await _cacheManager.registerFile(
        fileHash: payload.fileHash,
        filePath: targetPath,
      );

      return targetPath;
    } catch (e, stack) {
      AppLogger.error('[MEDIA] Error downloading/decrypting media', e, stack);
      return null;
    }
  }
}
