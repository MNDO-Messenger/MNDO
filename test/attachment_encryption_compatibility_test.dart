import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:aisat_connect/services/media_cache_manager.dart';
import 'package:aisat_connect/services/media_service.dart';
import 'package:crypto/crypto.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'streamed attachments decrypt with the original one-shot format',
    () async {
      final dir = await Directory.systemTemp.createTemp(
        'mndo_attachment_test_',
      );
      addTearDown(() => dir.delete(recursive: true));
      MediaCacheManager().setBaseDirForTesting(dir);
      final bytes = Uint8List.fromList(List.generate(140003, (i) => i % 251));
      final file = await File('${dir.path}/fixture.bin').writeAsBytes(bytes);
      final result = (await MediaService().prepareAndEncryptMedia(
        localFilePath: file.path,
      ))!;
      final payload = result.payload;
      expect(
        sha256.convert(result.encryptedBytes).toString(),
        payload.fileHash,
      );
      final box = SecretBox(
        result.encryptedBytes,
        nonce: base64Decode(payload.nonce),
        mac: Mac(base64Decode(payload.mac)),
      );
      expect(
        await AesGcm.with256bits().decrypt(
          box,
          secretKey: SecretKey(base64Decode(payload.key)),
        ),
        bytes,
      );
    },
  );
}
