/// Keeps conversations, audio and models out of iCloud Backup. iOS backs up
/// Documents and Application Support by default; we opt every app data
/// folder out so nothing leaves the phone that way.
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';

class BackupExclusion {
  static const _channel = MethodChannel('omilocal/backup');

  /// Folder paths and whether each is now excluded. Shown in Settings.
  static final Map<String, bool> status = {};

  static Future<void> apply() async {
    final folders = <String>{
      (await getApplicationDocumentsDirectory()).path, // models, SD card audio
      (await getApplicationSupportDirectory()).path,
      await getDatabasesPath(), // SQLite database
    };
    for (final path in folders) {
      try {
        status[path] = await _channel.invokeMethod<bool>('excludeFromBackup', path) ?? false;
      } catch (e) {
        status[path] = false;
        debugPrint('Could not exclude $path from backup: $e');
      }
    }
    debugPrint('Backup exclusion: $status');
  }

  static bool get allExcluded => status.isNotEmpty && status.values.every((v) => v);
}
