/// Sends conversations, memories and tasks to omi-sync on the NAS.
///
/// Changes are queued by SQLite triggers in sync_outbox (see DatabaseService),
/// so nothing is lost if the app is killed. This worker drains that queue
/// whenever the NAS is reachable: on start, when the app comes back to the
/// foreground, shortly after any change, and every 5 minutes. While the pendant
/// is streaming, the app keeps running in the background (audio + Bluetooth
/// background modes), so the timer keeps syncing then too.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;
import 'database_service.dart';
import 'home_relay.dart';
import 'offline_sync_service.dart';
import 'settings_service.dart';

class SyncService extends ChangeNotifier with WidgetsBindingObserver {
  SyncService._();
  static final SyncService instance = SyncService._();

  static const Duration periodic = Duration(minutes: 5);
  static const Duration changeDebounce = Duration(seconds: 10);
  static const Duration requestTimeout = Duration(seconds: 30);
  static const int maxBatchItems = 100;
  static const int maxBatchBytes = 3 * 1024 * 1024; // server accepts 5 MB

  /// For tests: swap the HTTP client.
  http.Client client = http.Client();

  /// For tests: skip the connectivity plugin.
  Future<bool> Function()? isOnWifiOverride;

  /// Where offline audio waits for upload (tests point it at a temp dir).
  Future<Directory> Function() audioUploadDir = OfflineSyncService.audioUploadDir;

  /// Where relayed pendant audio waits for upload (home transcription).
  Future<Directory> Function() streamDir = streamUploadDir;
  int _pendingStream = 0;
  int get pendingStream => _pendingStream;
  bool _streaming = false;
  DateTime? _streamRetryAfter;
  Timer? _streamTimer;
  int _pendingAudio = 0;
  int get pendingAudio => _pendingAudio;

  Timer? _timer;
  Timer? _debounce;
  bool _started = false;
  bool _syncing = false;
  int _failures = 0;
  DateTime? _retryAfter;
  int _pending = 0;
  StreamSubscription<List<ConnectivityResult>>? _connectivitySub;

  bool get isSyncing => _syncing;
  int get pendingCount => _pending;
  DateTime? get lastSyncAt => SettingsService.lastSyncAt;
  String get lastError => SettingsService.lastSyncError;
  DateTime? get retryAfter => _retryAfter;

  void start() {
    if (_started) return;
    _started = true;
    WidgetsBinding.instance.addObserver(this);
    DatabaseService.onChange = _onLocalChange;
    _timer = Timer.periodic(periodic, (_) => syncNow());
    // Relayed audio goes up within seconds; this catches anything that failed.
    _streamTimer = Timer.periodic(const Duration(seconds: 30), (_) => uploadStream());
    try {
      _connectivitySub = Connectivity().onConnectivityChanged.listen((_) {
        _resetBackoff();
        syncNow();
      });
    } catch (e) {
      debugPrint('Connectivity listener unavailable: $e');
    }
    refreshPending();
    syncNow();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _resetBackoff();
      syncNow();
    }
  }

  void _onLocalChange() {
    refreshPending();
    _debounce?.cancel();
    _debounce = Timer(changeDebounce, () => syncNow());
  }

  void _resetBackoff() {
    _failures = 0;
    _retryAfter = null;
  }

  Future<void> refreshPending() async {
    try {
      _pending = await DatabaseService.pendingSyncCount();
      notifyListeners();
    } catch (_) {}
  }

  Uri _uri(String base, String path) => Uri.parse('$base$path');

  Map<String, String> _headers(String token) => {
        'Content-Type': 'application/json',
        'Authorization': 'Bearer $token',
      };

  /// Used by Settings → Test connection. Returns a short human-readable result.
  Future<String> testConnection({required String url, required String token}) async {
    if (url.isEmpty) return 'Enter the NAS address first';
    if (token.isEmpty) return 'Enter the sync token first';
    try {
      final res = await client
          .get(_uri(url, '/v1/health'), headers: _headers(token))
          .timeout(const Duration(seconds: 10));
      if (res.statusCode == 200) return 'Connected';
      if (res.statusCode == 401) return 'Reached the NAS, but the token is wrong';
      return 'NAS answered HTTP ${res.statusCode}';
    } on TimeoutException {
      return 'No answer from $url (is Tailscale on?)';
    } catch (e) {
      return 'Could not reach $url: $e';
    }
  }

  Future<bool> _onWifi() async {
    if (isOnWifiOverride != null) return isOnWifiOverride!();
    final results = await Connectivity().checkConnectivity();
    return results.contains(ConnectivityResult.wifi) || results.contains(ConnectivityResult.ethernet);
  }

  /// Drains the outbox. [manual] ignores backoff (the Sync now button).
  /// Returns true if everything pending was sent.
  Future<bool> syncNow({bool manual = false}) async {
    if (_syncing) return false;
    if (!SettingsService.syncConfigured) return false;
    if (!manual && _retryAfter != null && DateTime.now().isBefore(_retryAfter!)) return false;

    _syncing = true;
    notifyListeners();
    try {
      if (SettingsService.syncWifiOnly && !await _onWifi()) {
        if (manual) SettingsService.lastSyncError = 'Waiting for Wi-Fi (Wi-Fi only is on)';
        return false;
      }
      final url = SettingsService.nasUrl;
      final token = SettingsService.syncToken;
      var invalid = 0;
      var batches = 0;

      // Bounded so a server that keeps accepting nothing can't loop forever.
      for (var round = 0; round < 1000; round++) {
        final entries = await DatabaseService.pendingSync(limit: maxBatchItems);
        if (entries.isEmpty) break;
        batches++;

        final items = <Map<String, dynamic>>[];
        final sent = <OutboxEntry>[];
        var bytes = 0;
        for (final e in entries) {
          final record = e.deleted ? null : await DatabaseService.syncRecord(e.entity, e.entityId);
          final item = <String, dynamic>{
            'type': e.entity,
            'id': e.entityId,
            'seq': e.seq,
            'deleted': record == null,
            if (record != null) 'record': record,
          };
          final size = utf8.encode(jsonEncode(item)).length;
          if (sent.isNotEmpty && bytes + size > maxBatchBytes) break;
          bytes += size;
          items.add(item);
          sent.add(e);
        }

        final res = await client
            .post(
              _uri(url, '/v1/sync'),
              headers: _headers(token),
              body: jsonEncode({'device_id': SettingsService.syncDeviceId, 'items': items}),
            )
            .timeout(requestTimeout);
        if (res.statusCode == 401) throw const SyncException('NAS rejected the token');
        if (res.statusCode != 200) throw SyncException('NAS answered HTTP ${res.statusCode}');

        final results = (jsonDecode(res.body)['results'] as List).cast<Map<String, dynamic>>();
        // applied / stale are done; invalid would fail forever, so drop it too
        // but report it. Only entries the server answered for are cleared.
        final answered = <String>{};
        for (final r in results) {
          answered.add('${r['type']}:${r['id']}:${r['seq']}');
          if (r['status'] == 'invalid') {
            invalid++;
            debugPrint('NAS rejected ${r['type']} ${r['id']}: ${r['error']}');
          }
        }
        final acked = sent.where((e) => answered.contains('${e.entity}:${e.entityId}:${e.seq}')).toList();
        if (acked.isEmpty) throw const SyncException('NAS accepted nothing from the batch');
        await DatabaseService.ackSync(acked);
        await refreshPending();
      }

      await _uploadAudio(url, token);
      await uploadStream();
      await _pullHomeConversations(url, token);
      await _pullSummaries(url, token);

      // Nothing to send: still check the NAS answers, so "Last synced" always
      // means the NAS was reached, and a wrong token or Tailscale being off
      // shows up before there's data waiting.
      if (batches == 0 && _uploadedThisRun == 0) {
        final res = await client.get(_uri(url, '/v1/health'), headers: _headers(token)).timeout(requestTimeout);
        if (res.statusCode == 401) throw const SyncException('NAS rejected the token');
        if (res.statusCode != 200) throw SyncException('NAS answered HTTP ${res.statusCode}');
      }

      SettingsService.lastSyncAt = DateTime.now();
      SettingsService.lastSyncError = invalid > 0 ? '$invalid item(s) rejected by the NAS' : '';
      _resetBackoff();
      return true;
    } catch (e) {
      _failures++;
      final minutes = [1, 2, 4, 8, 16, 30][(_failures - 1).clamp(0, 5)];
      _retryAfter = DateTime.now().add(Duration(minutes: minutes));
      SettingsService.lastSyncError = e is TimeoutException
          ? 'NAS not reachable (is Tailscale on?)'
          : e is SyncException
              ? e.message
              : 'Sync failed: $e';
      debugPrint('Sync failed ($_failures), retry in ${minutes}m: $e');
      return false;
    } finally {
      _syncing = false;
      await refreshPending();
      notifyListeners();
    }
  }

  int _uploadedThisRun = 0;

  /// Called when LLM summaries from the NAS changed (the app reloads its list).
  VoidCallback? onSummaries;

  static const _summaryCursorKey = 'ai_summary_cursor';
  static const _homeCursorKey = 'home_conversation_cursor';

  /// Pulls conversations the NAS transcribed from relayed audio. They're
  /// saved without going back into the outbox. An older omi-sync (404) is ignored.
  Future<void> _pullHomeConversations(String url, String token) async {
    var cursor = SettingsService.prefs.getString(_homeCursorKey);
    var changed = 0;
    for (var page = 0; page < 50; page++) {
      final uri = _uri(url, '/v1/conversations').replace(queryParameters: {if (cursor != null) 'since': cursor});
      final res = await client.get(uri, headers: _headers(token)).timeout(requestTimeout);
      if (res.statusCode == 404) return;
      if (res.statusCode == 401) throw const SyncException('NAS rejected the token');
      if (res.statusCode != 200) throw SyncException('NAS answered HTTP ${res.statusCode} for conversations');
      final body = jsonDecode(res.body) as Map<String, dynamic>;
      final items = (body['items'] as List? ?? const []).cast<Map<String, dynamic>>();
      changed += await DatabaseService.saveHomeConversations(items);
      final next = body['next'] as String?;
      if (next != null) await SettingsService.prefs.setString(_homeCursorKey, next);
      if (next == null || next == cursor || items.length < 200) break;
      cursor = next;
    }
    if (changed > 0) {
      debugPrint('NAS conversations: $changed changed');
      onSummaries?.call();
    }
  }

  /// Uploads relayed pendant audio, oldest first, deleting each chunk once the
  /// NAS has it. Runs apart from syncNow so a chunk goes up within seconds.
  Future<void> uploadStream() async {
    if (_streaming || !SettingsService.syncConfigured) return;
    if (_streamRetryAfter != null && DateTime.now().isBefore(_streamRetryAfter!)) return;
    _streaming = true;
    try {
      final dir = await streamDir();
      if (!dir.existsSync()) {
        _pendingStream = 0;
        return;
      }
      final chunks = dir.listSync().whereType<File>().map(StreamChunkFile.fromFile).whereType<StreamChunkFile>().toList()
        ..sort((a, b) => a.startMs.compareTo(b.startMs));
      _pendingStream = chunks.length;
      if (chunks.isEmpty) return;
      if (SettingsService.syncWifiOnly && !await _onWifi()) return;
      final url = SettingsService.nasUrl;
      final token = SettingsService.syncToken;
      for (final c in chunks) {
        final res = await client
            .put(
              _uri(url, '/v1/stream/${c.deviceKey}/${c.startMs}.ogg'),
              headers: {'Authorization': 'Bearer $token', 'Content-Type': 'audio/ogg'},
              body: await c.file.readAsBytes(),
            )
            .timeout(const Duration(seconds: 60));
        if (res.statusCode == 401) throw const SyncException('NAS rejected the token');
        if (res.statusCode != 200) throw SyncException('NAS answered HTTP ${res.statusCode} for relayed audio');
        await c.file.delete();
        _pendingStream--;
      }
      _streamRetryAfter = null;
    } catch (e) {
      // Away from home or the NAS is down: try again shortly; the chunks wait.
      _streamRetryAfter = DateTime.now().add(const Duration(seconds: 30));
      debugPrint('Relayed audio upload failed: $e');
    } finally {
      _streaming = false;
      notifyListeners();
    }
  }

  /// The NAS's view of the pendant's current conversation (GET /v1/live), or
  /// null if it can't be reached.
  Future<Map<String, dynamic>?> fetchLive(String deviceKey) async {
    if (!SettingsService.syncConfigured) return null;
    try {
      final uri = _uri(SettingsService.nasUrl, '/v1/live').replace(queryParameters: {'device': deviceKey});
      final res = await client.get(uri, headers: _headers(SettingsService.syncToken)).timeout(const Duration(seconds: 10));
      if (res.statusCode != 200) return null;
      return jsonDecode(res.body) as Map<String, dynamic>;
    } catch (_) {
      return null;
    }
  }

  /// Transcribes a short clip at home right away (pendant reminders).
  Future<String> transcribeClip(Uint8List ogg) async {
    if (!SettingsService.syncConfigured) throw const SyncException('NAS sync is not set up');
    final res = await client
        .post(
          _uri(SettingsService.nasUrl, '/v1/transcribe'),
          headers: {'Authorization': 'Bearer ${SettingsService.syncToken}', 'Content-Type': 'audio/ogg'},
          body: ogg,
        )
        .timeout(const Duration(seconds: 30));
    if (res.statusCode != 200) throw SyncException('NAS answered HTTP ${res.statusCode} for the clip');
    return (jsonDecode(res.body)['text'] as String? ?? '').trim();
  }

  /// Pulls the NAS's LLM summaries made since the last pull. They're stored
  /// apart from the conversations, so nothing goes back to the NAS. An older
  /// omi-sync without the endpoint (404) is ignored.
  Future<void> _pullSummaries(String url, String token) async {
    var cursor = SettingsService.prefs.getString(_summaryCursorKey);
    var changed = 0;
    for (var page = 0; page < 50; page++) {
      final uri = _uri(url, '/v1/enrichment').replace(queryParameters: {if (cursor != null) 'since': cursor});
      final res = await client.get(uri, headers: _headers(token)).timeout(requestTimeout);
      if (res.statusCode == 404) return;
      if (res.statusCode == 401) throw const SyncException('NAS rejected the token');
      if (res.statusCode != 200) throw SyncException('NAS answered HTTP ${res.statusCode} for summaries');
      final body = jsonDecode(res.body) as Map<String, dynamic>;
      final items = (body['items'] as List? ?? const []).cast<Map<String, dynamic>>();
      changed += await DatabaseService.saveAiSummaries(items);
      final next = body['next'] as String?;
      if (next != null) await SettingsService.prefs.setString(_summaryCursorKey, next);
      // The server includes the item at the cursor again, so a page that
      // doesn't move the cursor is the last one.
      if (next == null || next == cursor || items.length < 200) break;
      cursor = next;
    }
    if (changed > 0) {
      debugPrint('NAS summaries: $changed conversation(s) updated');
      onSummaries?.call();
    }
  }

  static final _audioName = RegExp(r'^(.+)__(\d+)\.ogg$');

  /// Uploads queued offline audio, oldest first; each file is deleted only
  /// after the NAS confirms it. Re-uploading the same piece overwrites it.
  Future<void> _uploadAudio(String url, String token) async {
    _uploadedThisRun = 0;
    final dir = await audioUploadDir();
    if (!dir.existsSync()) {
      _pendingAudio = 0;
      return;
    }
    final files = dir.listSync().whereType<File>().where((f) => f.path.endsWith('.ogg')).toList()
      ..sort((a, b) => a.path.compareTo(b.path));
    _pendingAudio = files.length;
    notifyListeners();
    for (final f in files) {
      final m = _audioName.firstMatch(f.uri.pathSegments.last);
      if (m == null) continue;
      final res = await client
          .put(
            _uri(url, '/v1/audio/${m.group(1)}/${m.group(2)}.ogg'),
            headers: {'Authorization': 'Bearer $token', 'Content-Type': 'audio/ogg'},
            body: await f.readAsBytes(),
          )
          .timeout(const Duration(seconds: 120));
      if (res.statusCode == 401) throw const SyncException('NAS rejected the token');
      if (res.statusCode != 200) throw SyncException('NAS answered HTTP ${res.statusCode} for audio');
      await f.delete();
      _uploadedThisRun++;
      _pendingAudio--;
      notifyListeners();
    }
  }

  @visibleForTesting
  void resetForTest() {
    _resetBackoff();
    _syncing = false;
    _streaming = false;
    _streamRetryAfter = null;
  }

  @override
  void dispose() {
    _timer?.cancel();
    _streamTimer?.cancel();
    _debounce?.cancel();
    _connectivitySub?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }
}

class SyncException implements Exception {
  final String message;
  const SyncException(this.message);
  @override
  String toString() => message;
}
