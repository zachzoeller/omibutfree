/// Sherpa-ONNX transcription service with real-time streaming ASR
/// Using streaming-zipformer-en-20M model for English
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
  sherpa.OnlineRecognizer? _recognizer;
  sherpa.OnlineStream? _stream;
  bool _isInitialized = false;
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
  
  // State for buffering
  String _lastText = '';

  // Audio position, in samples since processing started, for segment times
  int _samplesFed = 0;
  int _utteranceStartSample = 0;
  Timer? _emitTimer;
  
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

  static sherpa.OnlineRecognizerConfig recognizerConfig(String modelDir) {
    return sherpa.OnlineRecognizerConfig(
      model: sherpa.OnlineModelConfig(
        transducer: sherpa.OnlineTransducerModelConfig(
          encoder: '$modelDir/encoder.onnx',
          decoder: '$modelDir/decoder.onnx',
          joiner: '$modelDir/joiner.onnx',
        ),
        tokens: '$modelDir/tokens.txt',
        debug: false,
        numThreads: 2,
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

  /// Initialize Sherpa-ONNX with streaming ASR model
  Future<void> initialize() async {
    if (_isInitialized) return;
    
    try {
      debugPrint('Initializing Sherpa-ONNX...');
      
      // Check if model is downloaded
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
      debugPrint('Using model from: $modelDir');
      
      // Initialize sherpa-onnx bindings first
      sherpa.initBindings(testLibraryDir);
      final config = recognizerConfig(modelDir);
      
      _recognizer = sherpa.OnlineRecognizer(config);
      _stream = _recognizer!.createStream();
      
      _isInitialized = true;
      debugPrint('Sherpa-ONNX initialized successfully');
      
    } catch (e) {
      debugPrint('Failed to initialize Sherpa-ONNX: $e');
      onError?.call('Failed to initialize Sherpa-ONNX: $e');
      rethrow;
    }
  }

  /// Start processing audio
  void startProcessing() {
    if (!_isInitialized) {
      onError?.call('Sherpa-ONNX not initialized');
      return;
    }
    
    _lastText = '';
    _samplesFed = 0;
    _utteranceStartSample = 0;
    _isProcessing = true;
    _feedSilence(leadInSeconds);
    
    debugPrint('Sherpa-ONNX processing started');
  }

  /// Add audio data to stream (expects PCM16 format)
  void addAudio(Uint8List audioData) {
    if (!_isProcessing || _recognizer == null || _stream == null) return;
    
    try {
      // Convert PCM16 bytes to float samples
      final samples = _bytesToFloatSamples(audioData);
      
      // Feed to recognizer
      _stream!.acceptWaveform(sampleRate: sampleRate, samples: samples);
      _samplesFed += samples.length;
      
      // Process all ready frames
      while (_recognizer!.isReady(_stream!)) {
        _recognizer!.decode(_stream!);
      }
      
      // Check for valid endpoint (end of sentence/utterance)
      // This is crucial to avoid emitting partial duplicates
      final isEndpoint = _recognizer!.isEndpoint(_stream!);
      
      if (isEndpoint) {
        final result = _recognizer!.getResult(_stream!);
        if (result.text.isNotEmpty) {
          _lastText = result.text;
          _checkAndEmit(); // Emit the final segment
        }
      }
    } catch (e) {
      debugPrint('Sherpa-ONNX audio processing error: $e');
    }
  }
  
  /// Convert PCM16 bytes to float samples
  Float32List _bytesToFloatSamples(Uint8List bytes) {
    // Ensure we have an even number of bytes
    final validLength = bytes.length - (bytes.length % 2);
    if (validLength == 0) return Float32List(0);
    
    // Use ByteData for safe access regardless of buffer alignment
    final byteData = ByteData.sublistView(bytes, 0, validLength);
    final numSamples = validLength ~/ 2;
    final floatSamples = Float32List(numSamples);
    
    for (int i = 0; i < numSamples; i++) {
      final int16Value = byteData.getInt16(i * 2, Endian.little);
      floatSamples[i] = int16Value / 32768.0;
    }
    return floatSamples;
  }

  /// Emit segment and reset stream
  void _checkAndEmit() {
    if (_lastText.isEmpty) return;
    
    final text = tidyTranscriptText(_lastText);
    if (text.isEmpty) return;
    
    debugPrint('Sherpa finalized: $text');
    
    // Emit as segment, timed by how much audio had been fed
    final segment = TranscriptSegment(
      text: text,
      speakerId: 0,
      startTime: samplesToSeconds(_utteranceStartSample, sampleRate),
      endTime: samplesToSeconds(_samplesFed, sampleRate),
    );
    
    onTranscript?.call([segment]);
    
    // Reset stream for next utterance
    if (_recognizer != null && _stream != null) {
      _recognizer!.reset(_stream!);
      _lastText = '';
    }
    _utteranceStartSample = _samplesFed;
  }

  /// The model drops speech in its first ~0.5 s and decodes a little behind
  /// the audio, so a stream is primed with silence at the start and padded
  /// with silence before a flush. Not counted in segment times.
  static const double leadInSeconds = 0.5;
  static const double tailPaddingSeconds = 1.5; // Kroko decodes further behind the audio than the old model

  void _feedSilence(double seconds) {
    if (_recognizer == null || _stream == null) return;
    _stream!.acceptWaveform(
      sampleRate: sampleRate,
      samples: Float32List((sampleRate * seconds).round()),
    );
  }

  /// Emits the utterance in progress, if any, without waiting for an
  /// endpoint. Call before saving a conversation so the last words aren't lost.
  void flush() {
    if (!_isProcessing || _recognizer == null || _stream == null) return;
    try {
      _feedSilence(tailPaddingSeconds);
      while (_recognizer!.isReady(_stream!)) {
        _recognizer!.decode(_stream!);
      }
      final partial = _recognizer!.getResult(_stream!).text;
      if (partial.trim().isNotEmpty) {
        _lastText = partial;
        _checkAndEmit();
      }
    } catch (e) {
      debugPrint('Sherpa flush error: $e');
    }
  }

  /// Stop processing
  void stopProcessing() {
    _emitTimer?.cancel();
    _emitTimer = null;
    _isProcessing = false;
    
    // Emit any remaining text
    if (_lastText.isNotEmpty) {
      _checkAndEmit();
    }
    
    debugPrint('Sherpa-ONNX processing stopped');
  }

  /// Dispose resources
  void dispose() {
    stopProcessing();
    _stream?.free();
    _recognizer?.free();
    _stream = null;
    _recognizer = null;
    _isInitialized = false;
  }
}
