/// Downloads speech-recognition models, verifies them against pinned SHA-256
/// hashes, and extracts them. The source is the sherpa-onnx GitHub release
/// unless Settings → Model download address points somewhere else (e.g. the
/// NAS), in which case GitHub is never contacted.
import 'dart:io';
import 'dart:isolate';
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
    // Live transcription (Banafo Kroko community model, CC-BY-SA)
    'sherpa-onnx-streaming-zipformer-en-kroko-2025-08-06':
        'c8676e5ff9ac2a85296e53ee0fd4d5fb1db6770e7a7647166eeafe349ade6834',
    // Second pass on saved audio (NVIDIA Parakeet TDT 0.6B v2, CC-BY-4.0)
    'sherpa-onnx-nemo-parakeet-tdt-0.6b-v2-int8':
        '6fc4426b54aa549a0019b8a75b8dea59164e71790a37ac56a045ad57f915f714',
  };

  /// Single files (not archives), same release page.
  static const Map<String, String> sha256ByFile = {
    // Silero VAD (MIT): finds the speech in a recording for the second pass
    'silero_vad.onnx': '9e2449e1087496d8d4caba907f23e0bd3f78d91fa552479bb9c23ac09cbb1fd6',
  };

  /// Downloads one pinned file to [dest] (verified, then renamed into place).
  /// Concurrent calls for the same file share one download.
  static Future<void> downloadFile(String name, String dest) {
    final running = _inFlight[dest];
    if (running != null) return running;
    final f = _downloadFile(name, dest).whenComplete(() => _inFlight.remove(dest));
    _inFlight[dest] = f;
    return f;
  }

  static Future<void> _downloadFile(String name, String dest) async {
    final expected = sha256ByFile[name];
    if (expected == null) throw Exception('No pinned checksum for $name');
    final mirror = SettingsService.modelMirrorUrl;
    final url = '${mirror.isEmpty ? githubBase : mirror}/$name';
    final part = File('$dest.part');
    part.parent.createSync(recursive: true);
    final client = http.Client();
    try {
      final res = await client.send(http.Request('GET', Uri.parse(url)));
      if (res.statusCode != 200) throw Exception('Download of $name failed: HTTP ${res.statusCode}');
      final sink = _DigestSink();
      final hasher = sha256.startChunkedConversion(sink);
      final out = part.openWrite();
      await for (final chunk in res.stream) {
        hasher.add(chunk);
        out.add(chunk);
      }
      await out.close();
      hasher.close();
      if (sink.value.toString() != expected) {
        throw Exception('Checksum mismatch for $name; not using it.');
      }
      await part.rename(dest);
    } finally {
      client.close();
      if (part.existsSync()) part.deleteSync();
    }
  }

  static String urlFor(String modelName) {
    final mirror = SettingsService.modelMirrorUrl;
    return '${mirror.isEmpty ? githubBase : mirror}/$modelName.tar.bz2';
  }

  /// Downloads in progress, by target folder. Listening can start from several
  /// places at once (pendant auto-start, phone mic, SD card transcription);
  /// they must share one download instead of racing on the same files.
  static final Map<String, Future<void>> _inFlight = {};

  /// Downloads `<modelName>.tar.bz2` and extracts it so the model's files end
  /// up in `<modelsRoot>/<modelName>/`. The archive's top-level folder is the
  /// model name, so extracting into [modelsRoot] gives exactly that layout.
  /// Concurrent calls for the same model wait for the one already running.
  static Future<void> download({
    required String modelName,
    required String modelsRoot,
    void Function(double progress)? onProgress,
  }) {
    final key = '$modelsRoot/$modelName';
    final running = _inFlight[key];
    if (running != null) {
      debugPrint('$modelName is already downloading; waiting for it');
      return running;
    }
    final future = _download(modelName: modelName, modelsRoot: modelsRoot, onProgress: onProgress);
    _inFlight[key] = future;
    return future.whenComplete(() => _inFlight.remove(key));
  }

  /// Removes partial downloads and staging folders left by an interrupted run
  /// (app killed mid-download). Safe whenever no download is running there.
  static Future<void> cleanLeftovers(String modelsRoot) async {
    if (_inFlight.keys.any((k) => k.startsWith('$modelsRoot/'))) return;
    final root = Directory(modelsRoot);
    if (!root.existsSync()) return;
    for (final entry in root.listSync()) {
      final name = entry.uri.pathSegments.where((s) => s.isNotEmpty).last;
      if (name.endsWith('.tar.bz2') || name.endsWith('.part') || name.startsWith('.staging-')) {
        try {
          entry.deleteSync(recursive: true);
          debugPrint('Removed leftover $name');
        } catch (e) {
          debugPrint('Could not remove leftover $name: $e');
        }
      }
    }
    // extractFileToDisk decompresses to a dart_archive* folder in the temp dir;
    // only touch those when no download at all is running.
    if (_inFlight.isNotEmpty) return;
    try {
      for (final entry in Directory.systemTemp.listSync()) {
        if (entry is Directory && entry.path.split('/').last.startsWith('dart_archive')) {
          entry.deleteSync(recursive: true);
        }
      }
    } catch (_) {}
  }

  static Future<void> _download({
    required String modelName,
    required String modelsRoot,
    void Function(double progress)? onProgress,
  }) async {
    final expected = sha256ByModel[modelName];
    if (expected == null) {
      throw Exception('No pinned checksum for $modelName');
    }

    await cleanLeftovers(modelsRoot);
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
      // Unpacking bzip2 in Dart takes a while (~3 MB/s on a phone). On the
      // main isolate it froze the app until iOS killed it; run it aside.
      final archivePath = _withArchiveExtension(archive);
      final stagingPath = staging.path;
      await Isolate.run(() => extractFileToDisk(archivePath, stagingPath));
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
