import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:omi_local/models/conversation.dart';
import 'package:omi_local/services/sherpa_service.dart';
import 'package:omi_local/services/transcript_text.dart';

void main() {
  group('tidyTranscriptText', () {
    test('all-caps model output becomes sentence case', () {
      expect(tidyTranscriptText('THE BROWN CAT JUMPS OVER THE BLUE DOOR'), 'The brown cat jumps over the blue door');
    });
    test('keeps I and its contractions capitalized', () {
      expect(tidyTranscriptText("I THINK I'M DONE BUT I'LL CHECK IF IT IS"), "I think I'm done but I'll check if it is");
    });
    test('leaves mixed-case text (Whisper, Deepgram) alone apart from spacing', () {
      expect(tidyTranscriptText('  Meet Sarah at  NASA tomorrow. '), 'Meet Sarah at NASA tomorrow.');
    });
    test('empty stays empty', () {
      expect(tidyTranscriptText('   '), '');
    });
  });

  // Opt-in, runs the real streaming model on its sample recordings:
  // SHERPA_MODEL_DIR=<unpacked zipformer-en-20M> SHERPA_LIB_DIR=<sherpa_onnx_macos>/macos flutter test test/transcript_quality_test.dart
  final modelDir = Platform.environment['SHERPA_MODEL_DIR'];
  test('real model: segments get increasing timestamps and sentence case; flush keeps the last words', () async {
    SherpaService.testModelDir = modelDir;
    SherpaService.testLibraryDir = Platform.environment['SHERPA_LIB_DIR'];
    final segments = <TranscriptSegment>[];
    final service = SherpaService(onTranscript: segments.addAll);
    await service.initialize();
    expect(service.isInitialized, isTrue);
    service.startProcessing();

    // Two recordings back to back with a second of silence between, fed in
    // 100 ms chunks like the pendant does.
    Uint8List pcm(String name) {
      final bytes = File('${Platform.environment['SHERPA_WAVS'] ?? '$modelDir/test_wavs'}/$name').readAsBytesSync();
      return Uint8List.sublistView(bytes, 44); // skip the 44-byte WAV header
    }
    final silence = Uint8List(16000 * 2); // 1 s
    final audio = BytesBuilder()
      ..add(pcm('0.wav'))
      ..add(silence)
      ..add(pcm('1.wav'));
    final all = audio.toBytes();
    for (var i = 0; i < all.length; i += 3200) {
      service.addAudio(Uint8List.sublistView(all, i, (i + 3200).clamp(0, all.length)));
    }
    await service.flush(); // no trailing silence: the end only arrives via flush
    final beforeFlush = segments.where((s) => s.endTime < (all.length / 2 / 16000) - 0.01).length;
    service.dispose();

    final totalSeconds = all.length / 2 / 16000;
    for (final s in segments) {
      // ignore: avoid_print
      print('${s.startTime.toStringAsFixed(2)}–${s.endTime.toStringAsFixed(2)}  ${s.text}');
    }
    expect(segments.length, greaterThan(1));
    expect(segments.length, greaterThan(beforeFlush), reason: 'flush emitted the final utterance');
    expect(segments.first.startTime, 0);
    for (var i = 0; i < segments.length; i++) {
      final s = segments[i];
      expect(s.endTime, greaterThan(s.startTime));
      expect(s.endTime, lessThanOrEqualTo(totalSeconds + 0.01));
      if (i > 0) expect(s.startTime, closeTo(segments[i - 1].endTime, 1e-9));
      expect(s.text, isNot(equals(s.text.toUpperCase())), reason: 'not all caps');
      // (a continuation after the model splits a long sentence may start lowercase)
    }
    expect(segments.last.endTime, closeTo(totalSeconds, 0.01));
    final words = segments.map((s) => s.text.toLowerCase().replaceAll(RegExp(r'[^a-z ]'), '')).join(' ');
    expect(words, contains('after early nightfall the yellow lamps'));
    expect(words, contains('blessed soul in heaven'));
  }, skip: modelDir == null ? 'set SHERPA_MODEL_DIR and SHERPA_LIB_DIR to run' : false);
}
