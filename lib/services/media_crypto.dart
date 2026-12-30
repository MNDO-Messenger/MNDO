import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart';
import 'package:image/image.dart' as img;

typedef EncryptedMedia = ({
  Uint8List cipherText,
  List<int> key,
  List<int> nonce,
  List<int> mac,
  String fileHash,
  ImagePreview? preview,
});

typedef ImagePreview = ({String thumbnail, int width, int height});

/// Reads and encrypts a file with a new one-time AES-256-GCM key. Runs on
/// another thread so that large files do not freeze the screen.
Future<EncryptedMedia> encryptMediaFile(String path, {required bool isImage}) =>
    Isolate.run(() async {
      final bytes = File(path).readAsBytesSync();
      final aesGcm = AesGcm.with256bits();
      final secretKey = await aesGcm.newSecretKey();
      final box = await aesGcm.encrypt(
        bytes,
        secretKey: secretKey,
        nonce: aesGcm.newNonce(),
      );
      return (
        cipherText: _asUint8List(box.cipherText),
        key: await secretKey.extractBytes(),
        nonce: box.nonce,
        mac: box.mac.bytes,
        fileHash: crypto.sha256.convert(box.cipherText).toString(),
        preview: isImage ? createImagePreview(bytes) : null,
      );
    });

/// Decrypts downloaded media on another thread. Returns null when the data does
/// not match [fileHash], and throws when it fails authentication.
Future<Uint8List?> decryptMedia(
  List<int> cipherText, {
  required String fileHash,
  required List<int> key,
  required List<int> nonce,
  required List<int> mac,
}) => Isolate.run(() async {
  final actualHash = crypto.sha256.convert(cipherText).toString();
  if (actualHash != fileHash.toLowerCase()) return null;
  return _asUint8List(
    await AesGcm.with256bits().decrypt(
      SecretBox(cipherText, nonce: nonce, mac: Mac(mac)),
      secretKey: SecretKey(key),
    ),
  );
});

/// Creates a tiny (~1KB) blurry thumbnail that is shown while a photo loads.
ImagePreview? createImagePreview(Uint8List bytes) {
  try {
    final decoded = img.decodeImage(bytes);
    if (decoded == null) return null;
    final isWide = decoded.width > decoded.height;
    final thumbnail = img.copyResize(
      decoded,
      width: isWide ? 32 : null,
      height: isWide ? null : 32,
    );
    return (
      thumbnail: base64Encode(img.encodeJpg(thumbnail, quality: 35)),
      width: decoded.width,
      height: decoded.height,
    );
  } catch (_) {
    return null;
  }
}

Uint8List _asUint8List(List<int> bytes) =>
    bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
