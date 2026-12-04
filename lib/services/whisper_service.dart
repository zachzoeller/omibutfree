/// Whisper transcription service using Sherpa-ONNX offline recognition
/// Supports tiny and base model sizes for local speech-to-text
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/foundation.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;
import 'package:path_provider/path_provider.dart';
import '../models/conversation.dart';
import 'model_downloader.dart';
import 'transcript_text.dart';

class WhisperService {
  sherpa.OfflineRecognizer? _recognizer;
  bool _isInitialized = false;
  bool _isProcessing = false;
  
  final Function(List<TranscriptSegment>)? onTranscript;
  final Function(String)? onError;
  
  // Audio format settings
  static const int sampleRate = 16000;
  
  // Model info - configurable size
  final String modelSize; // 'tiny' or 'base'
  
  String get modelName => 'sherpa-onnx-whisper-$modelSize';
  
  // Audio buffer for batch processing
  List<double> _audioBuffer = [];

  // Samples already transcribed since processing started, for segment times
  int _samplesProcessed = 0;
  Timer? _processTimer;
  static const Duration _processInterval = Duration(seconds: 3); // Process every 3 seconds
  
  WhisperService({
    this.onTranscript,
    this.onError,
    this.modelSize = 'tiny', // Default to tiny for faster loading
  });

  bool get isInitialized => _isInitialized;
  bool get isProcessing => _isProcessing;

  /// Get the model directory path
  Future<String> _getModelDir() async {
    final appDir = await getApplicationDocumentsDirectory();
    return '${appDir.path}/whisper_models/$modelName';
  }

  /// Check if model is downloaded
  Future<bool> _isModelDownloaded() async {
    final modelDir = await _getModelDir();
    final encoderFile = File('$modelDir/$modelSize-encoder.onnx');
    return encoderFile.existsSync();
  }

  /// Download (from GitHub or the configured mirror), verify and extract
  Future<void> _downloadModel() async {
    final appDir = await getApplicationDocumentsDirectory();
    await ModelDownloader.download(
      modelName: modelName,
      modelsRoot: '${appDir.path}/whisper_models',
    );
  }

  /// Initialize Whisper with offline ASR model
  Future<void> initialize() async {
    if (_isInitialized) return;
    
    try {
      debugPrint('Initializing Whisper $modelSize...');
      
      // Check if model is downloaded
      if (!await _isModelDownloaded()) {
        debugPrint('Whisper model not found, downloading...');
        await _downloadModel();
      } else {
        // Tidy up after a download that was interrupted earlier.
        final appDir = await getApplicationDocumentsDirectory();
        await ModelDownloader.cleanLeftovers('${appDir.path}/whisper_models');
      }
      
      final modelDir = await _getModelDir();
      debugPrint('Using Whisper model from: $modelDir');
      
      // Initialize sherpa-onnx bindings first
      sherpa.initBindings();
      
      // Configure the Whisper model
      final whisperConfig = sherpa.OfflineWhisperModelConfig(
        encoder: '$modelDir/$modelSize-encoder.onnx',
        decoder: '$modelDir/$modelSize-decoder.onnx',
      );
      
      final modelConfig = sherpa.OfflineModelConfig(
        whisper: whisperConfig,
        tokens: '$modelDir/$modelSize-tokens.txt',
        debug: false,
        numThreads: 2,
      );
      
      final config = sherpa.OfflineRecognizerConfig(
        model: modelConfig,
      );
      
      _recognizer = sherpa.OfflineRecognizer(config);
      
      _isInitialized = true;
      debugPrint('Whisper $modelSize initialized successfully');
      
    } catch (e) {
      debugPrint('Failed to initialize Whisper: $e');
      onError?.call('Failed to initialize Whisper: $e');
      rethrow;
    }
  }

  /// Start processing audio
  void startProcessing() {
    if (!_isInitialized) {
      onError?.call('Whisper not initialized');
      return;
    }
    
    _audioBuffer = [];
    _samplesProcessed = 0;
    _isProcessing = true;
    
    // Start periodic processing timer
    _processTimer = Timer.periodic(_processInterval, (_) => _processBuffer());
    
    debugPrint('Whisper processing started');
  }

  /// Add audio data to buffer (expects PCM16 format)
  void addAudio(Uint8List audioData) {
    if (!_isProcessing || _recognizer == null) return;
    
    try {
      // Convert PCM16 bytes to float samples
      final samples = _bytesToFloatSamples(audioData);
      _audioBuffer.addAll(samples);
    } catch (e) {
      debugPrint('Whisper audio buffer error: $e');
    }
  }
  
  /// Convert PCM16 bytes to float samples
  List<double> _bytesToFloatSamples(Uint8List bytes) {
    // Ensure we have an even number of bytes
    final validLength = bytes.length - (bytes.length % 2);
    if (validLength == 0) return <double>[];
    
    // Use ByteData for safe access regardless of buffer alignment
    final byteData = ByteData.sublistView(bytes, 0, validLength);
    final numSamples = validLength ~/ 2;
    final floatSamples = <double>[];
    
    for (int i = 0; i < numSamples; i++) {
      final int16Value = byteData.getInt16(i * 2, Endian.little);
      floatSamples.add(int16Value / 32768.0);
    }
    return floatSamples;
  }

  /// Process the audio buffer
  /// [force] also processes a short tail (used when flushing/stopping).
  void _processBuffer({bool force = false}) {
    if (!_isProcessing || _recognizer == null || _audioBuffer.isEmpty) return;
    
    try {
      // Need at least 0.5 seconds of audio to process (0.1 s when flushing)
      final minSamples = force ? sampleRate ~/ 10 : sampleRate ~/ 2;
      if (_audioBuffer.length < minSamples) return;
      
      // Take the buffer and clear it
      final samples = Float32List.fromList(_audioBuffer.map((e) => e.toDouble()).toList());
      _audioBuffer = [];
      final startSample = _samplesProcessed;
      _samplesProcessed += samples.length;
      
      debugPrint('Processing ${samples.length} samples with Whisper...');
      
      // Create stream and process
      final stream = _recognizer!.createStream();
      stream.acceptWaveform(sampleRate: sampleRate, samples: samples);
      _recognizer!.decode(stream);
      
      final result = _recognizer!.getResult(stream);
      stream.free();
      
      if (result.text.isNotEmpty) {
        final text = tidyTranscriptText(result.text);
        if (text.isEmpty) return;
        debugPrint('Whisper recognized: $text');
        
        // Emit as segment, timed by its place in the audio
        final segment = TranscriptSegment(
          text: text,
          speakerId: 0,
          startTime: samplesToSeconds(startSample, sampleRate),
          endTime: samplesToSeconds(_samplesProcessed, sampleRate),
        );
        
        onTranscript?.call([segment]);
      }
    } catch (e) {
      debugPrint('Whisper processing error: $e');
    }
  }

  /// Stop processing
  /// Transcribes whatever audio is buffered now. Call before saving a
  /// conversation so the last few seconds aren't lost.
  void flush() => _processBuffer(force: true);

  void stopProcessing() {
    _processTimer?.cancel();
    _processTimer = null;
    // Process any remaining audio (must run before _isProcessing goes false)
    flush();
    _isProcessing = false;
    
    debugPrint('Whisper processing stopped');
  }

  /// Dispose resources
  void dispose() {
    stopProcessing();
    _recognizer?.free();
    _recognizer = null;
    _isInitialized = false;
  }
}
