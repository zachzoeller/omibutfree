import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:omi_local/services/sherpa_service.dart';

Float32List chunk(double amp, [int n = 1600]) => Float32List.fromList(List.filled(n, amp));

void main() {
  const rate = 16000; // chunks of 0.1 s
  test('passes speech and the trailing quiet, then skips', () {
    final g = QuietGate(rate);
    expect(g.take(chunk(0.1)), isNotNull);
    for (var i = 0; i < 30; i++) {
      expect(g.take(chunk(0.0005)), isNotNull, reason: 'quiet chunk $i is within the 3 s hold');
    }
    expect(g.take(chunk(0.0005)), isNull);
    expect(g.take(chunk(0.0005)), isNull);
  });

  test('speech after a skipped stretch comes with 0.5 s of pre-roll', () {
    final g = QuietGate(rate);
    for (var i = 0; i < 31; i++) {
      g.take(chunk(0));
    }
    for (var i = 0; i < 20; i++) {
      expect(g.take(chunk(0.0005)), isNull);
    }
    final out = g.take(chunk(0.1))!;
    expect(out.length, 1600 * 6, reason: '5 kept quiet chunks + the loud one');
    expect(out.last, closeTo(0.1, 1e-6));
    expect(g.take(chunk(0.0005))!.length, 1600, reason: 'back to passing as-is');
  });

  test('a steady noise floor above the threshold is never skipped', () {
    final g = QuietGate(rate);
    for (var i = 0; i < 100; i++) {
      expect(g.take(chunk(0.01)), isNotNull);
    }
  });
}
