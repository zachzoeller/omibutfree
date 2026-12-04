/// Second-pass transcription of saved audio with NVIDIA Parakeet TDT 0.6B v2
/// (CC-BY-4.0), on the phone. Much more accurate than any live model on
/// pendant audio, but needs the whole recording: used after a conversation
/// ends, for offline audio and for reminders.
///
/// Pendant audio is quiet (speech around -30 dBFS), so it is boosted first,
/// then Silero VAD (MIT) cuts it into speech stretches with a low threshold;
/// without both, whole sentences were dropped in tests on real recordings.
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

import '../models/conversation.dart';
import 'model_downloader.dart';
import 'transcript_text.dart';

const _sampleRate = 16000;

/// Raises quiet speech so the loud 5% of 100 ms windows sit near -20 dBFS
/// (gain 1-12x), with a soft limiter so peaks never clip.
Float32List boostSpeech(Float32List s) {
  const w = _sampleRate ~/ 10;
  final energies = <double>[];
  for (var i = 0; i + w <= s.length; i += w) {
    var e = 0.0;
    for (var j = i; j < i + w; j++) {
      e += s[j] * s[j];
    }
    energies.add(e / w);
  }
  if (energies.isEmpty) return s;
  energies.sort();
  final loud = math.sqrt(energies[(energies.length * 0.95).floor().clamp(0, energies.length - 1)]);
  final gain = loud <= 0 ? 1.0 : (0.1 / loud).clamp(1.0, 12.0);
  if (gain == 1.0) return s;
  final out = Float32List(s.length);
  for (var i = 0; i < s.length; i++) {
    final x = s[i] * gain;
    final e = math.exp(2 * x);
    out[i] = (e - 1) / (e + 1); // tanh
  }
  return out;
}

Float32List pcm16ToFloat(Uint8List pcm) {
  final bd = ByteData.sublistView(pcm, 0, pcm.length - pcm.length % 2);
  final n = bd.lengthInBytes ~/ 2;
  final out = Float32List(n);
  for (var i = 0; i < n; i++) {
    out[i] = bd.getInt16(i * 2, Endian.little) / 32768.0;
  }
  return out;
}

class ParakeetService {
  static const modelName = 'sherpa-onnx-nemo-parakeet-tdt-0.6b-v2-int8';
  static const vadFile = 'silero_vad.onnx';

  static Future<String> _root() async => '${(await getApplicationDocumentsDirectory()).path}/sherpa_models';
  static Future<String> modelDir() async => '${await _root()}/$modelName';
  static Future<String> vadPath() async => '${await _root()}/$vadFile';

  static Future<bool> isReady() async =>
      File('${await modelDir()}/encoder.int8.onnx').existsSync() && File(await vadPath()).existsSync();

  /// Downloads model and VAD if missing (~460 MB; callers decide when).
  static Future<void> ensureDownloaded() async {
    final root = await _root();
    if (!File('${await modelDir()}/encoder.int8.onnx').existsSync()) {
      await ModelDownloader.download(modelName: modelName, modelsRoot: root);
    }
    if (!File(await vadPath()).existsSync()) {
      await ModelDownloader.downloadFile(vadFile, await vadPath());
    }
  }

  static sherpa.OfflineRecognizer _recognizer(String modelDir) => sherpa.OfflineRecognizer(
        sherpa.OfflineRecognizerConfig(
          model: sherpa.OfflineModelConfig(
            transducer: sherpa.OfflineTransducerModelConfig(
              encoder: '$modelDir/encoder.int8.onnx',
              decoder: '$modelDir/decoder.int8.onnx',
              joiner: '$modelDir/joiner.int8.onnx',
            ),
            modelType: 'nemo_transducer',
            tokens: '$modelDir/tokens.txt',
            numThreads: 2,
            debug: false,
          ),
        ),
      );

  /// Whole recording → timed segments (times from the start of [pcm]).
  /// Synchronous and CPU-heavy: use [transcribeInBackground].
  static List<TranscriptSegment> transcribeAll(String modelDir, String vadModel, Uint8List pcm, {String? libraryDir}) {
    sherpa.initBindings(libraryDir);
    final samples = boostSpeech(pcm16ToFloat(pcm));
    final recognizer = _recognizer(modelDir);
    final vad = sherpa.VoiceActivityDetector(
      config: sherpa.VadModelConfig(
        sileroVad: sherpa.SileroVadModelConfig(
          model: vadModel,
          threshold: 0.3,
          minSilenceDuration: 0.5,
          minSpeechDuration: 0.25,
          maxSpeechDuration: 20,
        ),
        sampleRate: _sampleRate,
        numThreads: 1,
        debug: false,
      ),
      bufferSizeInSeconds: 60,
    );
    final segments = <TranscriptSegment>[];
    void drain() {
      while (!vad.isEmpty()) {
        final seg = vad.front();
        vad.pop();
        final stream = recognizer.createStream();
        stream.acceptWaveform(samples: seg.samples, sampleRate: _sampleRate);
        recognizer.decode(stream);
        final text = tidyTranscriptText(recognizer.getResult(stream).text);
        stream.free();
        if (text.isEmpty) continue;
        final start = seg.start / _sampleRate;
        segments.add(TranscriptSegment(
          text: text,
          speakerId: 0,
          startTime: start,
          endTime: start + seg.samples.length / _sampleRate,
        ));
      }
    }

    try {
      const window = 512;
      for (var i = 0; i + window <= samples.length; i += window) {
        vad.acceptWaveform(Float32List.sublistView(samples, i, i + window));
        drain();
      }
      vad.flush();
      drain();
      return segments;
    } finally {
      vad.free();
      recognizer.free();
    }
  }

  /// A short clip (a reminder) → text. Falls back to decoding the whole clip
  /// when the VAD finds no speech in it.
  static String transcribeClip(String modelDir, String vadModel, Uint8List pcm, {String? libraryDir}) {
    final segs = transcribeAll(modelDir, vadModel, pcm, libraryDir: libraryDir);
    if (segs.isNotEmpty) return segs.map((s) => s.text).join(' ');
    final recognizer = _recognizer(modelDir);
    try {
      final stream = recognizer.createStream();
      stream.acceptWaveform(samples: boostSpeech(pcm16ToFloat(pcm)), sampleRate: _sampleRate);
      recognizer.decode(stream);
      final text = tidyTranscriptText(recognizer.getResult(stream).text);
      stream.free();
      return text;
    } finally {
      recognizer.free();
    }
  }

  static Future<List<TranscriptSegment>> transcribeInBackground(Uint8List pcm) async {
    final dir = await modelDir();
    final vad = await vadPath();
    return Isolate.run(() => transcribeAll(dir, vad, pcm));
  }

  static Future<String> transcribeClipInBackground(Uint8List pcm) async {
    final dir = await modelDir();
    final vad = await vadPath();
    return Isolate.run(() => transcribeClip(dir, vad, pcm));
  }
}
