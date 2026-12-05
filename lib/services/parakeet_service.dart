/// Second-pass transcription of saved audio with NVIDIA Parakeet TDT 0.6B v2
/// (CC-BY-4.0), on the phone. Much more accurate than any live model on
/// pendant audio, but needs the whole recording: used after a conversation
/// ends, for offline audio and for reminders.
///
/// Pendant audio is quiet (speech around -30 dBFS), so it is boosted first,
/// then Silero VAD (MIT) cuts it into speech stretches with a low threshold;
/// without both, whole sentences were dropped in tests on real recordings.
import 'debug_log.dart';
import 'dart:async';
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
    final recognizer = _recognizer(modelDir);
    try {
      return _transcribeWith(recognizer, vadModel, pcm);
    } finally {
      recognizer.free();
    }
  }

  static List<TranscriptSegment> _transcribeWith(sherpa.OfflineRecognizer recognizer, String vadModel, Uint8List pcm) {
    final samples = boostSpeech(pcm16ToFloat(pcm));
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
    }
  }

  /// A short clip (a reminder) → text. Falls back to decoding the whole clip
  /// when the VAD finds no speech in it.
  static String transcribeClip(String modelDir, String vadModel, Uint8List pcm, {String? libraryDir}) {
    sherpa.initBindings(libraryDir);
    final recognizer = _recognizer(modelDir);
    try {
      return _clipWith(recognizer, vadModel, pcm);
    } finally {
      recognizer.free();
    }
  }

  static String _clipWith(sherpa.OfflineRecognizer recognizer, String vadModel, Uint8List pcm) {
    final segs = _transcribeWith(recognizer, vadModel, pcm);
    if (segs.isNotEmpty) return segs.map((s) => s.text).join(' ');
    {
      final stream = recognizer.createStream();
      stream.acceptWaveform(samples: boostSpeech(pcm16ToFloat(pcm)), sampleRate: _sampleRate);
      recognizer.decode(stream);
      final text = tidyTranscriptText(recognizer.getResult(stream).text);
      stream.free();
      return text;
    }
  }

  // ---------------------------------------------------------------------
  // One long-lived worker isolate holds the model (~650 MB in memory) and
  // handles requests one at a time. Loading a copy per request let a
  // reminder and a second-pass job each load one at once, and iOS killed
  // the app for memory. The worker exits after [idleTimeout] to give the
  // memory back.

  static Duration idleTimeout = const Duration(seconds: 60);

  /// Tests on a Mac: model/VAD paths and the native library folder.
  static String? testModelDir, testVadPath, testLibraryDir;

  /// Whether the worker currently holds the model in memory.
  static bool get workerRunning => _worker != null;
  static SendPort? _worker;
  static Isolate? _isolate;
  static Future<SendPort>? _starting;
  static Timer? _idle;
  static Future<void> _queue = Future.value();

  static Future<SendPort> _ensureWorker() {
    if (_worker != null) return Future.value(_worker);
    return _starting ??= () async {
      final dir = testModelDir ?? await modelDir();
      final vad = testVadPath ?? await vadPath();
      final ready = ReceivePort();
      dlog('parakeet: spawning worker');
      _isolate = await Isolate.spawn(_workerMain, [ready.sendPort, dir, vad, testLibraryDir]);
      final port = await ready.first as SendPort;
      dlog('parakeet: worker ready');
      _worker = port;
      _starting = null;
      return port;
    }();
  }

  static void _stopWorker() {
    _idle?.cancel();
    _isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
    _worker = null;
  }

  /// Frees the model (about 1 GB) once any request in progress is done, so
  /// iOS is less likely to end the app while it records in the background.
  static Future<void> shutdown() {
    final done = _queue.then((_) {
      if (_worker != null) dlog('parakeet: worker stopped (app in background)');
      _stopWorker();
    });
    _queue = done;
    return done;
  }

  static Future<Object?> _request(String op, Uint8List pcm) {
    final done = Completer<Object?>();
    // Strictly one request at a time, in arrival order.
    _queue = _queue.then((_) async {
      _idle?.cancel();
      try {
        final port = await _ensureWorker();
        final reply = ReceivePort();
        port.send([op, TransferableTypedData.fromList([pcm]), reply.sendPort]);
        final result = await reply.first;
        reply.close();
        if (result is List && result.isNotEmpty && result.first == 'error') {
          done.completeError(Exception(result[1]));
        } else {
          done.complete(result);
        }
      } catch (e) {
        done.completeError(e);
      } finally {
        _idle = Timer(idleTimeout, _stopWorker);
      }
    });
    return done.future;
  }

  static Future<List<TranscriptSegment>> transcribeInBackground(Uint8List pcm) async {
    final rows = await _request('all', pcm) as List;
    return [
      for (final r in rows.cast<List>())
        TranscriptSegment(text: r[0] as String, speakerId: 0, startTime: r[1] as double, endTime: r[2] as double),
    ];
  }

  static Future<String> transcribeClipInBackground(Uint8List pcm) async => await _request('clip', pcm) as String;
}

/// Worker isolate: loads the model once, then serves requests.
void _workerMain(List<Object?> args) {
  final main = args[0] as SendPort;
  final dir = args[1] as String;
  final vad = args[2] as String;
  sherpa.initBindings(args[3] as String?);
  final recognizer = ParakeetService._recognizer(dir);
  final inbox = ReceivePort();
  main.send(inbox.sendPort);
  inbox.listen((msg) {
    final m = msg as List;
    final op = m[0] as String;
    final pcm = (m[1] as TransferableTypedData).materialize().asUint8List();
    final reply = m[2] as SendPort;
    try {
      if (op == 'clip') {
        reply.send(ParakeetService._clipWith(recognizer, vad, pcm));
      } else {
        final segs = ParakeetService._transcribeWith(recognizer, vad, pcm);
        reply.send([for (final s in segs) [s.text, s.startTime, s.endTime]]);
      }
    } catch (e) {
      reply.send(['error', '$e']);
    }
  });
}
