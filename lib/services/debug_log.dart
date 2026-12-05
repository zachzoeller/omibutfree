/// Crash-proof diagnostic log: Documents/debug.log, written synchronously and
/// flushed on every line so the last lines survive iOS killing the app
/// (SharedPreferences writes can be lost on SIGKILL). Each line carries the
/// app's resident memory, so memory pressure shows up before a kill.
/// Kept small: trimmed to the last ~2000 lines at startup.
import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter/foundation.dart';

class DebugLog {
  static RandomAccessFile? _file;
  static Timer? _heartbeat;

  static Future<void> init(String documentsPath) async {
    try {
      final f = File('$documentsPath/debug.log');
      if (f.existsSync() && f.lengthSync() > 400 * 1024) {
        final lines = f.readAsLinesSync();
        f.writeAsStringSync('${lines.skip(lines.length - 2000).join('\n')}\n');
      }
      _file = f.openSync(mode: FileMode.append);
      log('---- app start ---- (iOS memory headroom ${_headroomMb()} MB)');
      // Memory every 2 s for the first 3 minutes after start (shows a climb
      // toward the iOS limit before a silent kill), then once a minute. A gap
      // in the minute beats while the app is in the background means iOS
      // suspended it.
      var ticks = 0;
      _heartbeat = Timer.periodic(const Duration(seconds: 2), (t) {
        log('heartbeat');
        if (++ticks >= 90) {
          t.cancel();
          _heartbeat = Timer.periodic(const Duration(minutes: 1), (_) => log('heartbeat ${_cpuPercent()}'));
        }
      });
    } catch (e) {
      debugPrint('DebugLog init failed: $e');
    }
  }

  /// What iOS still lets the app allocate before ending it (iOS only).
  static String _headroomMb() {
    if (!Platform.isIOS) return '?';
    try {
      final f = DynamicLibrary.process()
          .lookupFunction<Size Function(), int Function()>('os_proc_available_memory');
      return '${f() ~/ (1024 * 1024)}';
    } catch (_) {
      return '?';
    }
  }

  static int? _lastCpuUs;
  static DateTime? _lastCpuAt;

  /// The app's CPU use since the last call, as % of one core. iOS ends a
  /// background app above 80% over a minute.
  static String _cpuPercent() {
    try {
      final clock = DynamicLibrary.process().lookupFunction<UnsignedLong Function(), int Function()>('clock');
      final us = clock(); // microseconds of CPU time on Darwin
      final now = DateTime.now();
      final prev = _lastCpuUs, at = _lastCpuAt;
      _lastCpuUs = us;
      _lastCpuAt = now;
      if (prev == null || at == null) return 'cpu=?';
      final wall = now.difference(at).inMicroseconds;
      return 'cpu=${(100 * (us - prev) / wall).round()}%';
    } catch (_) {
      return 'cpu=?';
    }
  }

  static int get rssMb => ProcessInfo.currentRss ~/ (1024 * 1024);

  static void log(String message) {
    final line = '${DateTime.now().toIso8601String().substring(11, 23)} rss=${rssMb}MB $message';
    debugPrint(line);
    final f = _file;
    if (f == null) return;
    try {
      f.writeStringSync('$line\n');
      f.flushSync();
    } catch (_) {}
  }

  static void stopHeartbeat() => _heartbeat?.cancel();
}

void dlog(String message) => DebugLog.log(message);
