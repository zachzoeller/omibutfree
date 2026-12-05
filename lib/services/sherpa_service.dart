import 'dart:math' as math;
/// Sherpa-ONNX transcription service with real-time streaming ASR
/// Using streaming-zipformer-en-20M model for English
import 'debug_log.dart';
import 'dart:async';
import 'dart:isolate';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/foundation.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;
import 'package:path_provider/path_provider.dart';
import '../models/conversation.dart';
import 'model_downloader.dart';
import 'transcript_text.dart';

class SherpaService {
  bool _isInitialized = false;

  /// Audio that arrives while the model is still loading is kept here and
  /// transcribed once it's ready, so recording can start at once.
  final List<Uint8List> _backlog = [];
  int _backlogBytes = 0;
  bool _buffering = true;
  static const _maxBacklogBytes = 16000 * 2 * 300; // 5 minutes
  bool _isProcessing = false;
  
  final Function(List<TranscriptSegment>)? onTranscript;
  final Function(String)? onError;
  
  // Audio format settings
  static const int sampleRate = 16000;
  
  // Model info
  /// Live model: Banafo Kroko 2025 community model (CC-BY-SA). Chosen over
  /// the 20M zipformer after a test on real pendant audio (see commit log).
  static const String modelName = 'sherpa-onnx-streaming-zipformer-en-kroko-2025-08-06';

  /// Models this app used before; deleted to free space.
  static const List<String> obsoleteModels = ['sherpa-onnx-streaming-zipformer-en-20M-2023-02-17'];
  

  
  SherpaService({
    this.onTranscript,
    this.onError,
  });

  bool get isInitialized => _isInitialized;
  bool get isProcessing => _isProcessing;

  /// Get the model directory path
  /// Tests: use an unpacked model folder and a native library folder on the
  /// Mac instead of the app's Documents and bundled library.
  @visibleForTesting
  static String? testModelDir;
  @visibleForTesting
  static String? testLibraryDir;

  Future<String> _getModelDir() async {
    if (testModelDir != null) return testModelDir!;
    final appDir = await getApplicationDocumentsDirectory();
    return '${appDir.path}/sherpa_models/$modelName';
  }

  /// Check if model is downloaded
  Future<bool> _isModelDownloaded() async {
    final modelDir = await _getModelDir();
    final encoderFile = File('$modelDir/encoder.onnx');
    return encoderFile.existsSync();
  }

  /// Download (from GitHub or the configured mirror), verify and extract
  Future<void> _downloadModel() async {
    final appDir = await getApplicationDocumentsDirectory();
    await ModelDownloader.download(
      modelName: modelName,
      modelsRoot: '${appDir.path}/sherpa_models',
    );
  }


  /// Model folder, downloading the model first if needed.
  Future<String> ensureModel() async {
    if (!await _isModelDownloaded()) await _downloadModel();
    return _getModelDir();
  }

  static sherpa.OnlineRecognizerConfig recognizerConfig(String modelDir, {int threads = 2}) {
    return sherpa.OnlineRecognizerConfig(
      model: sherpa.OnlineModelConfig(
        transducer: sherpa.OnlineTransducerModelConfig(
          encoder: '$modelDir/encoder.onnx',
          decoder: '$modelDir/decoder.onnx',
          joiner: '$modelDir/joiner.onnx',
        ),
        tokens: '$modelDir/tokens.txt',
        debug: false,
        numThreads: threads,
      ),
      enableEndpoint: true,
    );
  }

  /// Transcribes a whole recording (16 kHz mono PCM16) in one go, with the
  /// same timing, lead-in, padding and casing rules as live transcription.
  /// Synchronous and CPU-heavy: run it with Isolate.run (see
  /// [transcribeInBackground]).
  static List<TranscriptSegment> transcribeAll(String modelDir, Uint8List pcm, {String? libraryDir}) {
    sherpa.initBindings(libraryDir);
    final recognizer = sherpa.OnlineRecognizer(recognizerConfig(modelDir));
    final stream = recognizer.createStream();
    final segments = <TranscriptSegment>[];
    var fed = 0;
    var utteranceStart = 0;

    void emit(String raw) {
      final text = tidyTranscriptText(raw);
      if (text.isNotEmpty) {
        segments.add(TranscriptSegment(
          text: text,
          speakerId: 0,
          startTime: samplesToSeconds(utteranceStart, sampleRate),
          endTime: samplesToSeconds(fed, sampleRate),
        ));
      }
      recognizer.reset(stream);
      utteranceStart = fed;
    }

    try {
      stream.acceptWaveform(sampleRate: sampleRate, samples: Float32List((sampleRate * leadInSeconds).round()));
      final bd = ByteData.sublistView(pcm, 0, pcm.length - pcm.length % 2);
      final total = bd.lengthInBytes ~/ 2;
      const chunk = sampleRate ~/ 10; // 100 ms, like the pendant stream
      for (var i = 0; i < total; i += chunk) {
        final n = (i + chunk > total ? total : i + chunk) - i;
        final samples = Float32List(n);
        for (var j = 0; j < n; j++) {
          samples[j] = bd.getInt16((i + j) * 2, Endian.little) / 32768.0;
        }
        stream.acceptWaveform(sampleRate: sampleRate, samples: samples);
        fed += n;
        while (recognizer.isReady(stream)) {
          recognizer.decode(stream);
        }
        if (recognizer.isEndpoint(stream)) {
          final text = recognizer.getResult(stream).text;
          if (text.trim().isNotEmpty) {
            emit(text);
          } else {
            recognizer.reset(stream);
            utteranceStart = fed;
          }
        }
      }
      stream.acceptWaveform(sampleRate: sampleRate, samples: Float32List((sampleRate * tailPaddingSeconds).round()));
      stream.inputFinished();
      while (recognizer.isReady(stream)) {
        recognizer.decode(stream);
      }
      final last = recognizer.getResult(stream).text;
      if (last.trim().isNotEmpty) emit(last);
      return segments;
    } finally {
      stream.free();
      recognizer.free();
    }
  }

  /// [transcribeAll] on a background isolate so the app stays responsive.
  static Future<List<TranscriptSegment>> transcribeInBackground(String modelDir, Uint8List pcm, {String? libraryDir}) {
    return Isolate.run(() => transcribeAll(modelDir, pcm, libraryDir: libraryDir));
  }

  // -------------------------------------------------------------------
  // Live transcription runs in a worker isolate: decoding on the main
  // isolate could stall the UI long enough under load for iOS to kill the
  // app (watchdog 0x8BADF00D). The main isolate only forwards PCM and
  // receives finished segments.

  Isolate? _isolate;
  SendPort? _worker;
  ReceivePort? _inbox;
  int _flushId = 0;
  final Map<int, Completer<void>> _flushes = {};

  /// The model drops speech in its first ~0.5 s and decodes behind the
  /// audio, so a stream is primed with silence at the start and padded with
  /// silence before a flush. Not counted in segment times.
  static const double leadInSeconds = 0.5;
  static const double tailPaddingSeconds = 1.5; // Kroko decodes further behind the audio than the old model

  /// Initialize Sherpa-ONNX with the streaming model (in its worker).
  /// Overlapping calls (connect and start-listening fire close together)
  /// share one load: each used to spawn its own worker, and the replaced
  /// ones kept a copy of the model in memory with nothing to stop them.
  Future<void>? _initializing;

  Future<void> initialize() {
    if (_isInitialized) return Future.value();
    return _initializing ??= _initialize().whenComplete(() => _initializing = null);
  }

  Future<void> _initialize() async {
    try {
      debugPrint('Initializing Sherpa-ONNX...');
      if (!await _isModelDownloaded()) {
        debugPrint('Model not found, downloading...');
        await _downloadModel();
      } else if (testModelDir == null) {
        // Tidy up after a download that was interrupted earlier.
        final appDir = await getApplicationDocumentsDirectory();
        await ModelDownloader.cleanLeftovers('${appDir.path}/sherpa_models');
        for (final old in obsoleteModels) {
          final d = Directory('${appDir.path}/sherpa_models/$old');
          if (d.existsSync()) d.deleteSync(recursive: true);
        }
      }
      final modelDir = await _getModelDir();

      final inbox = ReceivePort();
      final ready = Completer<SendPort>();
      inbox.listen((msg) {
        final m = msg as List;
        switch (m[0]) {
          case 'ready':
            ready.complete(m[1] as SendPort);
          case 'error':
            if (!ready.isCompleted) ready.completeError(Exception(m[1]));
            debugPrint('Live transcriber error: ${m[1]}');
          case 'seg':
            final seg = TranscriptSegment(
                text: m[1] as String, speakerId: 0, startTime: m[2] as double, endTime: m[3] as double);
            debugPrint('Sherpa finalized: ${seg.text}');
            onTranscript?.call([seg]);
          case 'flushed':
            _flushes.remove(m[1] as int)?.complete();
          case 'stat':
            final fed = m[1] as int, skipped = m[2] as int;
            dlog('live: last ${(fed / sampleRate).round()} s, skipped ${(100 * skipped / fed).round()}% as quiet '
                '(level ${(m[3] as double).toStringAsFixed(4)})');
        }
      });
      _inbox = inbox;
      dlog('live: spawning Kroko worker');
      _isolate = await Isolate.spawn(_liveWorkerMain, [inbox.sendPort, modelDir, testLibraryDir]);
      _worker = await ready.future.timeout(const Duration(seconds: 60));
      dlog('live: Kroko ready');
      _isInitialized = true;
      debugPrint('Sherpa-ONNX initialized successfully');
    } catch (e) {
      debugPrint('Failed to initialize Sherpa-ONNX: $e');
      onError?.call('Failed to initialize Sherpa-ONNX: $e');
      rethrow;
    }
  }

  /// Start processing audio (fresh timing, primed stream).
  void startProcessing() {
    if (!_isInitialized) {
      onError?.call('Sherpa-ONNX not initialized');
      return;
    }
    _worker!.send(['start']);
    _isProcessing = true;
    _buffering = false;
    if (_backlog.isNotEmpty) {
      dlog('live: transcribing ${(_backlogBytes / 32000).toStringAsFixed(0)} s recorded while Kroko loaded');
      for (final b in _backlog) {
        _worker!.send(['audio', TransferableTypedData.fromList([b])]);
      }
      _backlog.clear();
      _backlogBytes = 0;
    }
    debugPrint('Sherpa-ONNX processing started');
  }

  /// Add audio (PCM16, 16 kHz mono). Returns at once; decoding happens in
  /// the worker.
  void addAudio(Uint8List audioData) {
    if (audioData.isEmpty) return;
    if (_buffering && !_isProcessing) {
      if (_backlogBytes + audioData.length <= _maxBacklogBytes) {
        _backlog.add(audioData);
        _backlogBytes += audioData.length;
      }
      return;
    }
    if (!_isProcessing || _worker == null) return;
    _worker!.send(['audio', TransferableTypedData.fromList([audioData])]);
  }

  /// Emits the utterance in progress, if any, without waiting for an
  /// endpoint. Completes once every segment for audio sent so far has been
  /// delivered to [onTranscript]. Await it before saving a conversation or
  /// finishing a reminder so the last words land in the right place.
  Future<void> flush() {
    if (!_isProcessing || _worker == null) return Future.value();
    final id = ++_flushId;
    final done = Completer<void>();
    _flushes[id] = done;
    _worker!.send(['flush', id]);
    return done.future.timeout(const Duration(seconds: 10), onTimeout: () {
      _flushes.remove(id);
    });
  }

  /// Stop processing (call flush() first to keep the last words).
  void stopProcessing() {
    _isProcessing = false;
    debugPrint('Sherpa-ONNX processing stopped');
  }

  /// Dispose resources
  void dispose() {
    stopProcessing();
    _buffering = false;
    _backlog.clear();
    _backlogBytes = 0;
    for (final c in _flushes.values) {
      if (!c.isCompleted) c.complete();
    }
    _flushes.clear();
    _isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
    _worker = null;
    _inbox?.close();
    _inbox = null;
    _isInitialized = false;
  }

}

void _liveWorkerMain(List<Object?> args) {
  final main = args[0] as SendPort;
  try {
    sherpa.initBindings(args[2] as String?);
    // One thread: in the background iOS runs the app on the slow cores and
    // ends it above 80% CPU over a minute; two threads mostly add overhead.
    final recognizer = sherpa.OnlineRecognizer(SherpaService.recognizerConfig(args[1] as String, threads: 1));
    var stream = recognizer.createStream();
    var fed = 0;
    var utteranceStart = 0;
    const rate = SherpaService.sampleRate;
    final gate = QuietGate(rate);
    var statFed = 0, statSkipped = 0;
    const statNextAt = rate * 60;

    void silence(double seconds) =>
        stream.acceptWaveform(sampleRate: rate, samples: Float32List((rate * seconds).round()));

    void emit(String raw) {
      final text = tidyTranscriptText(raw);
      if (text.isNotEmpty) {
        main.send(['seg', text, samplesToSeconds(utteranceStart, rate), samplesToSeconds(fed, rate)]);
      }
      recognizer.reset(stream);
      utteranceStart = fed;
    }

    final inbox = ReceivePort();
    inbox.listen((msg) {
      final m = msg as List;
      try {
        switch (m[0]) {
          case 'start':
            stream.free();
            stream = recognizer.createStream();
            fed = 0;
            utteranceStart = 0;
            gate.reset();
            silence(SherpaService.leadInSeconds);
          case 'audio':
            final bytes = (m[1] as TransferableTypedData).materialize().asUint8List();
            final bd = ByteData.sublistView(bytes, 0, bytes.length - bytes.length % 2);
            final n = bd.lengthInBytes ~/ 2;
            final samples = Float32List(n);
            for (var i = 0; i < n; i++) {
              samples[i] = bd.getInt16(i * 2, Endian.little) / 32768.0;
            }
            final pass = gate.take(samples);
            fed += n;
            statFed += n;
            if (pass == null) {
              statSkipped += n; // a long quiet stretch: skip decoding it
            } else {
              if (pass.length > n && recognizer.getResult(stream).text.trim().isEmpty) {
                // Speech after a quiet stretch: the utterance starts with
                // the pre-roll, not where the last one ended.
                recognizer.reset(stream);
                utteranceStart = fed - pass.length;
              }
              stream.acceptWaveform(sampleRate: rate, samples: pass);
              while (recognizer.isReady(stream)) {
                recognizer.decode(stream);
              }
            }
            if (statFed >= statNextAt) {
              main.send(['stat', statFed, statSkipped, gate.level]);
              statFed = 0;
              statSkipped = 0;
            }
            if (recognizer.isEndpoint(stream)) {
              final text = recognizer.getResult(stream).text;
              if (text.trim().isNotEmpty) {
                emit(text);
              } else {
                recognizer.reset(stream);
                utteranceStart = fed;
              }
            }
          case 'flush':
            silence(SherpaService.tailPaddingSeconds);
            while (recognizer.isReady(stream)) {
              recognizer.decode(stream);
            }
            final partial = recognizer.getResult(stream).text;
            if (partial.trim().isNotEmpty) emit(partial);
            main.send(['flushed', m[1]]);
        }
      } catch (e) {
        main.send(['error', '$e']);
        if (m[0] == 'flush') main.send(['flushed', m[1]]);
      }
    });
    main.send(['ready', inbox.sendPort]);
  } catch (e) {
    main.send(['error', '$e']);
  }
}

/// Skips decoding long quiet stretches, which is most of a day: Kroko costs
/// the same CPU for silence as for speech. Audio passes while anything louder
/// than [threshold] was heard in the last [holdSeconds] (enough trailing
/// quiet for Kroko to close the utterance). While skipping, the last
/// [prerollSeconds] are kept and sent ahead of the next loud chunk so the
/// first word isn't clipped.
class QuietGate {
  QuietGate(this.rate, {this.threshold = 0.004, double holdSeconds = 3, double prerollSeconds = 0.5})
      : _hold = (rate * holdSeconds).round(),
        _preroll = (rate * prerollSeconds).round();

  final int rate;
  final double threshold;
  final int _hold, _preroll;
  int _sinceLoud = 0;
  final List<Float32List> _kept = [];
  int _keptLen = 0;

  /// RMS of the latest chunk, for the log.
  double level = 0;

  void reset() {
    _sinceLoud = 0;
    _kept.clear();
    _keptLen = 0;
  }

  /// Audio to decode for [samples]: null to skip, or [samples] preceded by
  /// the pre-roll when speech resumes after a skipped stretch.
  Float32List? take(Float32List samples) {
    var sum = 0.0;
    for (final s in samples) {
      sum += s * s;
    }
    level = samples.isEmpty ? 0 : math.sqrt(sum / samples.length);
    final loud = level >= threshold;
    final skipping = _sinceLoud >= _hold;
    if (loud) {
      _sinceLoud = 0;
    } else {
      _sinceLoud += samples.length;
    }
    if (!loud && skipping) {
      _kept.add(samples);
      _keptLen += samples.length;
      while (_kept.isNotEmpty && _keptLen - _kept.first.length >= _preroll) {
        _keptLen -= _kept.removeAt(0).length;
      }
      return null;
    }
    if (_kept.isEmpty) return samples;
    final out = Float32List(_keptLen + samples.length);
    var o = 0;
    for (final k in _kept) {
      out.setAll(o, k);
      o += k.length;
    }
    out.setAll(o, samples);
    reset();
    return out;
  }
}
