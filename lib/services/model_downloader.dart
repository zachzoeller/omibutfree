/// Downloads speech-recognition models, verifies them against pinned SHA-256
/// hashes, and extracts them. The source is the sherpa-onnx GitHub release
/// unless Settings → Model download address points somewhere else (e.g. the
/// NAS), in which case GitHub is never contacted.
import 'dart:io';
import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'settings_service.dart';

class ModelDownloader {
  static const String githubBase =
      'https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models';

  /// SHA-256 of each archive as published on 2026-12-04. A mirror must serve
  /// byte-identical files; anything else is rejected.
  static const Map<String, String> sha256ByModel = {
    'sherpa-onnx-streaming-zipformer-en-20M-2023-02-17':
        '9c559283e8498d3fe95913c79ca1cb454bb26281ac2b102b41306c7d752765d9',
    'sherpa-onnx-whisper-tiny':
        'c46116994e539aa165266d96b325252728429c12535eb9d8b6a2b10f129e66b1',
    'sherpa-onnx-whisper-base':
        '911b2083efd7c0dca2ac3b358b75222660dc09fb716d64fbfc417ba6c99ff3de',
  };

  static String urlFor(String modelName) {
    final mirror = SettingsService.modelMirrorUrl;
    return '${mirror.isEmpty ? githubBase : mirror}/$modelName.tar.bz2';
  }

  /// Downloads `<modelName>.tar.bz2` and extracts it so the model's files end
  /// up in `<modelsRoot>/<modelName>/`. The archive's top-level folder is the
  /// model name, so extracting into [modelsRoot] gives exactly that layout.
  static Future<void> download({
    required String modelName,
    required String modelsRoot,
    void Function(double progress)? onProgress,
  }) async {
    final expected = sha256ByModel[modelName];
    if (expected == null) {
      throw Exception('No pinned checksum for $modelName');
    }

    final root = Directory(modelsRoot)..createSync(recursive: true);
    final archive = File('${root.path}/$modelName.tar.bz2.part');
    final staging = Directory('${root.path}/.staging-$modelName');
    final target = Directory('${root.path}/$modelName');

    final url = urlFor(modelName);
    debugPrint('Downloading $modelName from $url');

    final client = http.Client();
    try {
      final response = await client.send(http.Request('GET', Uri.parse(url)));
      if (response.statusCode != 200) {
        throw Exception('Model download failed: HTTP ${response.statusCode}');
      }

      // Stream to disk while hashing, so a 200 MB archive never sits in memory.
      final total = response.contentLength ?? 0;
      var received = 0;
      final digestSink = _DigestSink();
      final hasher = sha256.startChunkedConversion(digestSink);
      final out = archive.openWrite();
      await for (final chunk in response.stream) {
        hasher.add(chunk);
        out.add(chunk);
        received += chunk.length;
        if (total > 0) onProgress?.call(received / total);
      }
      await out.close();
      hasher.close();

      final actual = digestSink.value.toString();
      if (actual != expected) {
        throw Exception(
          'Checksum mismatch for $modelName (got $actual). '
          'The download was corrupted or the file was changed; not using it.',
        );
      }

      // Extract to a staging folder and move into place only when complete,
      // so an interrupted extraction never looks like an installed model.
      if (staging.existsSync()) staging.deleteSync(recursive: true);
      await extractFileToDisk(_withArchiveExtension(archive), staging.path);
      final extracted = Directory('${staging.path}/$modelName');
      if (!extracted.existsSync()) {
        throw Exception('Archive for $modelName had an unexpected layout');
      }
      if (target.existsSync()) target.deleteSync(recursive: true);
      extracted.renameSync(target.path);
      debugPrint('Model $modelName ready at ${target.path}');
    } finally {
      client.close();
      if (archive.existsSync()) archive.deleteSync();
      final named = File(archive.path.replaceAll(RegExp(r'\.part$'), ''));
      if (named.existsSync()) named.deleteSync();
      if (staging.existsSync()) staging.deleteSync(recursive: true);
    }
  }

  /// extractFileToDisk picks the decoder from the file extension.
  static String _withArchiveExtension(File partFile) {
    final named = partFile.path.replaceAll(RegExp(r'\.part$'), '');
    partFile.renameSync(named);
    return named;
  }
}

class _DigestSink implements Sink<Digest> {
  late Digest value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}
