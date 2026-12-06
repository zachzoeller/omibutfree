/// Coordinates offline audio: on every pendant connection it sets the
/// pendant's clock, works out which storage protocol the firmware speaks,
/// fetches unread audio (ring storage, firmware 3.0.20+) and turns it into
/// conversations. Batches already fetched but not yet transcribed are picked
/// up again at app start.
import 'debug_log.dart';
import 'home_relay.dart';
import 'sync_service.dart';
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import '../models/conversation.dart';
import 'ble_service.dart';
import 'database_service.dart';
import 'offline_audio.dart';
import 'opus_decoder_service.dart';
import 'refine_service.dart';
import 'ring_protocol.dart';
import 'ring_sync.dart';
import 'settings_service.dart';
import 'sherpa_service.dart';

class OfflineSyncService extends ChangeNotifier {
  Future<void> Function(Conversation c)? _save;

  bool _running = false;
  String _status = '';
  String _lastError = '';
  String? _firmware;
  StorageProtocol _protocol = StorageProtocol.unknown;
  bool? _clockSet;
  DateTime? _lastFetchAt;
  int _lastFetchedRecords = 0;
  int _droppedPackets = 0;
  int _pendingBatches = 0;
  double? _progress;

  bool get isRunning => _running;
  String get status => _status;
  String get lastError => _lastError;
  String? get firmware => _firmware;
  StorageProtocol get protocol => _protocol;
  bool? get clockSet => _clockSet;
  DateTime? get lastFetchAt => _lastFetchAt;
  int get lastFetchedRecords => _lastFetchedRecords;
  int get droppedPackets => _droppedPackets;
  int get pendingBatches => _pendingBatches;
  double? get progress => _progress;

  void configure({required Future<void> Function(Conversation c) save}) => _save = save;

  static Future<Directory> audioDir() async =>
      Directory('${(await getApplicationDocumentsDirectory()).path}/offline_audio');

  /// Ogg files waiting to be uploaded to the NAS (SyncService drains it).
  static Future<Directory> audioUploadDir() async => Directory('${(await audioDir()).path}/upload');

  void _set(String status, {double? progress}) {
    _status = status;
    _progress = progress;
    notifyListeners();
  }

  /// A connect that arrived while other offline work was running: handled
  /// as soon as that work ends (it used to be dropped, so the pendant's clock
  /// and stored audio waited for the next reconnect).
  (BleService, String)? _waitingConnect;

  void _runWaitingConnect() {
    final w = _waitingConnect;
    _waitingConnect = null;
    if (w != null) unawaited(onConnected(w.$1, deviceKey: w.$2));
  }

  /// Call when the pendant connects.
  Future<void> onConnected(BleService ble, {required String deviceKey}) async {
    if (_running) {
      dlog('offline: connect while busy, queued');
      _waitingConnect = (ble, deviceKey);
      return;
    }
    _running = true;
    _lastError = '';
    try {
      dlog('offline: connected, setting clock');
      _clockSet = await ble.syncTime();
      _firmware = await ble.readFirmwareVersion();
      dlog('offline: clock=$_clockSet firmware=$_firmware');
      _protocol = storageProtocolFor(_firmware);
      // Kept so it can be checked later (Settings screen, debugging)
      SettingsService.prefs.setString('pendant_firmware', _firmware ?? '');
      SettingsService.prefs.setBool('pendant_clock_set', _clockSet ?? false);
      notifyListeners();

      if (_protocol == StorageProtocol.ring) {
        final status = await ble.readRingStatus();
        dlog('offline: ring unread=${status?.unreadPackets}');
        if (status != null && status.unreadPackets > 0) {
          await _fetchRing(ble, status);
        }
      }
      dlog('offline: processing');
      await _process(deviceKey);
      dlog('offline: done');
    } catch (e) {
      _lastError = '$e';
      dlog('offline: failed $e');
      debugPrint('Offline sync failed: $e');
    } finally {
      SettingsService.prefs.setString('offline_last_error', _lastError);
      _running = false;
      _set('');
      await refreshPending();
      _runWaitingConnect();
    }
  }

  /// Set while the app is in the background: transcribing stored audio runs
  /// Kroko flat out next to live transcription, which pushes the app past
  /// iOS's background CPU limit. Fetching from the pendant still happens;
  /// transcribing waits (between batches) until the app is opened.
  bool paused = false;

  /// Call at app start: finishes batches fetched earlier but not transcribed.
  Future<void> processPending({required String deviceKey}) async {
    if (_running || (paused && !SettingsService.useHome)) return;
    _running = true;
    try {
      await _process(deviceKey);
    } catch (e) {
      _lastError = '$e';
    } finally {
      _running = false;
      _set('');
      await refreshPending();
      _runWaitingConnect();
    }
  }

  Future<void> refreshPending() async {
    _pendingBatches = pendingRingFiles(await audioDir()).length;
    notifyListeners();
  }

  Future<void> _fetchRing(BleService ble, RingStatus status) async {
    final link = await ble.openStorageLink();
    if (link == null) return;
    _set('Fetching offline audio from Omi…', progress: 0);
    try {
      final trace = <String>['status: unread=${status.unreadPackets} used=${status.usedBytes} rtc=${status.rtcValid}'];
      void saveTrace() => SettingsService.prefs.setString('offline_debug_log', trace.take(200).join('\n'));
      final result = await RingSyncSession(
        link: link,
        outDir: await audioDir(),
        log: (line) {
          dlog('ring: $line');
          trace.add(line);
          if (trace.length <= 200) saveTrace();
        },
        onProgress: (got, total) => _set('Fetching offline audio from Omi…', progress: total == 0 ? null : got / total),
      ).run();
      _lastFetchAt = DateTime.now();
      _lastFetchedRecords = result.records;
      _droppedPackets = result.droppedPackets;
      SettingsService.prefs.setString('offline_last_fetch',
          '${_lastFetchAt!.toIso8601String()} records=${result.records} batches=${result.files} dropped=${result.droppedPackets}');
      debugPrint('Fetched ${result.records} records in ${result.files} batch(es); dropped on pendant: ${result.droppedPackets}');
    } finally {
      await link.close();
    }
  }

  Future<void> _process(String deviceKey) async {
    final dir = await audioDir();
    if (pendingRingFiles(dir).isEmpty) return;
    if (SettingsService.useHome && SettingsService.syncConfigured) {
      // Nothing heavy on the phone: send it home, background or not.
      final out = await streamUploadDir();
      final key = safeKey(deviceKey);
      var chunks = 0;
      for (final f in pendingRingFiles(dir)) {
        _set('Sending offline audio home…');
        chunks += await relayRingFile(f, (start, frames) => queueChunk(out, key, start, frames));
      }
      dlog('offline: queued $chunks chunk(s) for home transcription');
      unawaited(SyncService.instance.uploadStream());
      return;
    }
    if (_save == null) return;
    if (paused) {
      dlog('offline: ${pendingRingFiles(dir).length} batch(es) wait for the app to be opened');
      return;
    }
    dlog('offline: ${pendingRingFiles(dir).length} batch(es) to transcribe');

    final decoder = OpusDecoderService();
    await decoder.initialize();
    try {
      final modelDir = await SherpaService().ensureModel();
      final processor = OfflineAudioProcessor(
        deviceKey: deviceKey.isEmpty ? 'omi' : deviceKey,
        decode: (Uint8List frame) => decoder.decode(frame),
        transcribe: (pcm) => SherpaService.transcribeInBackground(modelDir, pcm),
        save: _save!,
        load: DatabaseService.getConversation,
        refine: (id, offset, frames) => RefineService.instance.addJob(id, offset, frames),
        keepAudio: (id, firstSeq, ogg) async {
          final up = await audioUploadDir();
          up.createSync(recursive: true);
          final f = File('${up.path}/${id}__$firstSeq.ogg');
          final tmp = File('${f.path}.tmp');
          await tmp.writeAsBytes(ogg, flush: true);
          await tmp.rename(f.path);
        },
      );
      final saved = await processor.processAll(dir, onStatus: (s) => _set(s), shouldStop: () => paused);
      dlog(paused
          ? 'offline: paused (app in background), ${pendingRingFiles(dir).length} batch(es) left'
          : 'offline: transcribed, $saved conversation save(s)');
      unawaited(RefineService.instance.process());
    } finally {
      decoder.dispose();
    }
  }
}
