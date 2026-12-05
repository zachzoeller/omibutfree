import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:omi_local/models/conversation.dart';
import 'package:omi_local/services/parakeet_service.dart';
import 'package:omi_local/services/refine_service.dart';
import 'package:omi_local/services/transcript_text.dart';

TranscriptSegment seg(String t, double a, double b) => TranscriptSegment(text: t, speakerId: 0, startTime: a, endTime: b);

void main() {
  group('boost', () {
    double rms(Float32List s) => math.sqrt(s.fold<double>(0, (a, x) => a + x * x) / s.length);
    Float32List tone(double amp, int n) => Float32List.fromList([for (var i = 0; i < n; i++) amp * math.sin(i * 0.3)]);

    test('quiet speech is raised toward -20 dBFS without clipping', () {
      final quiet = tone(0.03, 16000 * 3); // about -33 dBFS RMS, like the pendant
      final out = boostSpeech(quiet);
      expect(rms(out), greaterThan(0.07));
      expect(out.every((x) => x.abs() < 1.0), isTrue);
    });

    test('gain is capped at 12x and loud audio is left alone', () {
      final silent = tone(0.0005, 16000);
      expect(rms(boostSpeech(silent)) / rms(silent), lessThanOrEqualTo(12.01));
      final loud = tone(0.3, 16000);
      expect(identical(boostSpeech(loud), loud), isTrue);
    });
  });

  test('frame files round-trip and survive a torn write', () async {
    final dir = Directory.systemTemp.createTempSync('frames');
    final f = File('${dir.path}/x.opus');
    final sink = f.openWrite();
    final frames = [for (var i = 1; i <= 50; i++) Uint8List.fromList(List.filled(i, i))];
    for (final fr in frames) {
      writeFrames(sink, fr);
    }
    await sink.close();
    final bytes = f.readAsBytesSync();
    expect(readFrames(bytes).length, 50);
    expect(readFrames(Uint8List.sublistView(bytes, 0, bytes.length - 3)).length, 49);
    dir.deleteSync(recursive: true);
  });

  test('a zero-filled hole (app killed mid-write) is skipped, not decoded as hours of audio', () {
    // The real damaged job: 3 KB of frames, then ~1.9 MB mostly zeros.
    final good = BytesBuilder();
    for (var i = 0; i < 30; i++) {
      good.add([94, 0, ...List.filled(94, 7)]);
    }
    final bytes = Uint8List.fromList([...good.takeBytes(), ...List.filled(1800000, 0), 94, 0, ...List.filled(94, 7)]);
    final frames = readFrames(bytes);
    expect(frames.length, 31);
    expect(frames.every((f) => f.length == 94), isTrue);
    // A length no Opus frame can have: framing is lost, stop.
    expect(readFrames(Uint8List.fromList([2, 0, 1, 1, 0xff, 0xff, 1, 2, 3])).length, 1);
  });

  group('replacing a piece of a conversation', () {
    final existing = [seg('A', 0, 2), seg('b', 10, 12), seg('c', 20, 22), seg('D', 40, 41)];

    test('only the job range is replaced; times are shifted by the offset', () {
      final out = replaceRange(existing, [seg('better b', 0.5, 2), seg('better c', 10, 12)], 9.5, 25);
      expect(out.map((s) => s.text), ['A', 'better b', 'better c', 'D']);
      expect(out[1].startTime, 10.0);
      expect(out[2].startTime, 19.5);
    });

    test('a live conversation (offset 0) is replaced whole', () {
      final out = replaceRange(existing, [seg('all new', 0, 41)], 0, 41);
      expect(out.map((s) => s.text), ['all new']);
    });

    test('if the second pass hears nothing, the live text stays', () {
      expect(replaceRange(existing, [], 0, 41), same(existing));
    });

    test('running the same job twice gives the same result', () {
      final refined = [seg('x', 0, 1)];
      final once = replaceRange(existing, refined, 9.5, 25);
      final twice = replaceRange(once, refined, 9.5, 25);
      expect(twice.map((s) => '${s.text}@${s.startTime}'), once.map((s) => '${s.text}@${s.startTime}'));
    });
  });

  group('live audio recorder', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('rec'));
    tearDown(() => dir.deleteSync(recursive: true));
    Uint8List fr(int v) => Uint8List.fromList([v, v, v]);

    test('a saved conversation leaves one job with all its frames', () async {
      final r = LiveAudioRecorder(dir.path);
      for (var i = 0; i < 100; i++) {
        r.append('conv-1', fr(i));
      }
      expect(await r.finish('conv-1'), isTrue);
      final job = File('${dir.path}/conv-1__0.opus');
      expect(readFrames(job.readAsBytesSync()).length, 100);
      expect(RefineJob.fromFile(job)!.conversationId, 'conv-1');
      expect(dir.listSync().where((e) => e.path.endsWith('.part')), isEmpty);
    });

    test('a dropped conversation leaves nothing; a new one starts clean', () async {
      final r = LiveAudioRecorder(dir.path);
      r.append('dropped', fr(1));
      r.append('next', fr(2)); // switching conversations discards the first
      r.discard();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(dir.listSync(), isEmpty);
      expect(await r.finish('next'), isFalse);
    });

    test('finish for a different conversation does nothing', () async {
      final r = LiveAudioRecorder(dir.path);
      r.append('a', fr(1));
      expect(await r.finish('b'), isFalse);
      expect(r.isOpen, isTrue);
    });
  });

  test('job names carry the offset in milliseconds', () {
    final j = RefineJob.fromFile(File('/x/abc-123__61500.opus'))!;
    expect(j.conversationId, 'abc-123');
    expect(j.offsetSeconds, 61.5);
    expect(RefineJob.fromFile(File('/x/notajob.opus')), isNull);
  });

  test('segments starting with the previous full stop are cleaned', () {
    expect(tidyTranscriptText('. And this is what I was excited about'), 'And this is what I was excited about');
    expect(tidyTranscriptText(', so'), 'so');
  });

  // Opt-in: the shared worker handles a second-pass job and a reminder that
  // arrive together (on the phone this loaded two models and iOS killed the
  // app), and frees the model when idle.
  test('real Parakeet worker: concurrent requests are served one at a time', () async {
    Uint8List pcm(String path) {
      final b = File(path).readAsBytesSync();
      var i = 12;
      while (String.fromCharCodes(b.sublist(i, i + 4)) != 'data') {
        i += 8 + ByteData.sublistView(b, i + 4, i + 8).getUint32(0, Endian.little);
      }
      return Uint8List.sublistView(b, i + 8);
    }

    ParakeetService.testModelDir = Platform.environment['PARAKEET_DIR'];
    ParakeetService.testVadPath = Platform.environment['VAD'];
    ParakeetService.testLibraryDir = Platform.environment['SHERPA_LIB_DIR'];
    ParakeetService.idleTimeout = const Duration(milliseconds: 500);
    final audio = pcm(Platform.environment['PENDANT_WAV']!);
    final clip = Uint8List.sublistView(audio, 16000 * 2 * 10, 16000 * 2 * 20);
    final results = await Future.wait([
      ParakeetService.transcribeInBackground(audio),
      ParakeetService.transcribeClipInBackground(clip),
      ParakeetService.transcribeInBackground(audio),
    ]);
    final a = results[0] as List<TranscriptSegment>;
    final b = results[2] as List<TranscriptSegment>;
    expect(a.map((s) => s.text).join(' ').toLowerCase(), contains('touch screen'));
    expect(b.map((s) => s.text), a.map((s) => s.text), reason: 'same model, same answer');
    expect((results[1] as String).toLowerCase(), contains('touch'));
    expect(ParakeetService.workerRunning, isTrue);
    await Future<void>.delayed(const Duration(seconds: 1));
    expect(ParakeetService.workerRunning, isFalse, reason: 'model freed when idle');
  }, skip: Platform.environment['PARAKEET_DIR'] == null ? 'set PARAKEET_DIR, VAD, PENDANT_WAV, SHERPA_LIB_DIR' : false,
      timeout: const Timeout(Duration(minutes: 5)));

  // Opt-in, real Parakeet on real pendant audio:
  // PARAKEET_DIR=… VAD=…/silero_vad.onnx PENDANT_WAV=…/33705.wav SHERPA_LIB_DIR=… flutter test test/refine_test.dart
  final pk = Platform.environment['PARAKEET_DIR'];
  test('real Parakeet: pendant recording and a reminder-length clip', () {
    Uint8List pcm(String path) {
      final b = File(path).readAsBytesSync();
      var i = 12;
      while (String.fromCharCodes(b.sublist(i, i + 4)) != 'data') {
        i += 8 + ByteData.sublistView(b, i + 4, i + 8).getUint32(0, Endian.little);
      }
      return Uint8List.sublistView(b, i + 8);
    }

    final lib = Platform.environment['SHERPA_LIB_DIR'];
    final audio = pcm(Platform.environment['PENDANT_WAV']!);
    final segs = ParakeetService.transcribeAll(pk!, Platform.environment['VAD']!, audio, libraryDir: lib);
    final text = segs.map((s) => s.text.toLowerCase()).join(' ');
    // ignore: avoid_print
    print(segs.map((s) => '${s.startTime.toStringAsFixed(1)}–${s.endTime.toStringAsFixed(1)} ${s.text}').join('\n'));
    expect(text, contains('touch screen'));
    expect(text, contains('android'));
    for (var i = 1; i < segs.length; i++) {
      expect(segs[i].startTime, greaterThanOrEqualTo(segs[i - 1].endTime - 0.01));
    }
    // First 6 s as a short clip, like a reminder
    final clip = Uint8List.sublistView(audio, 0, 16000 * 2 * 6);
    final said = ParakeetService.transcribeClip(pk, Platform.environment['VAD']!, clip, libraryDir: lib);
    // ignore: avoid_print
    print('clip: $said');
  }, skip: pk == null ? 'set PARAKEET_DIR, VAD, PENDANT_WAV, SHERPA_LIB_DIR' : false, timeout: const Timeout(Duration(minutes: 5)));
}
