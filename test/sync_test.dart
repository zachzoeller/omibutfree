import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:omi_local/models/conversation.dart';
import 'package:omi_local/services/database_service.dart';
import 'package:omi_local/services/home_relay.dart';
import 'package:omi_local/services/settings_service.dart';
import 'package:omi_local/services/sync_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

final t0 = DateTime.utc(2026, 12, 4, 15, 14);

Conversation convo(String id, {String title = 'Lunch plans'}) => Conversation(
      id: id,
      createdAt: t0,
      title: title,
      summary: 'Agreed on tacos.',
      segments: [
        TranscriptSegment(text: 'Want tacos?', speakerId: 0, startTime: 10, endTime: 12, isUser: true),
        TranscriptSegment(text: 'Sure.', speakerId: 1, startTime: 13, endTime: 14),
      ],
    );

Future<List<Map<String, Object?>>> outbox() async =>
    (await DatabaseService.database).query('sync_outbox', orderBy: 'seq');

/// Minimal stand-in for omi-sync: records requests, answers per [respond].
class FakeNas {
  late HttpServer server;
  final requests = <Map<String, dynamic>>[];
  final auth = <String?>[];
  int status = 200;
  int healthChecks = 0;
  /// LLM summaries served at GET /v1/enrichment, and the `since` of each pull.
  final summaries = <Map<String, dynamic>>[];
  final pulls = <String?>[];
  final uploads = <String, int>{}; // path → bytes
  /// Conversations the home PC transcribed, served at GET /v1/conversations.
  final homeConversations = <Map<String, dynamic>>[];
  String Function(Map<String, dynamic> item) itemStatus = (_) => 'applied';
  Future<void> Function()? beforeReply;

  String get url => 'http://127.0.0.1:${server.port}';

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      if (req.method == 'PUT') {
        final bytes = await req.fold<List<int>>([], (a, b) => a..addAll(b));
        uploads[req.uri.path] = bytes.length;
        auth.add(req.headers.value('authorization'));
        req.response.statusCode = status;
        req.response.write('{"ok":true}');
        await req.response.close();
        return;
      }
      if (req.method == 'GET' && req.uri.path == '/v1/conversations') {
        final since = req.uri.queryParameters['since'];
        final items = homeConversations.where((s) => since == null || (s['changed_at'] as String).compareTo(since) >= 0).toList();
        req.response.write(jsonEncode({'ok': true, 'items': items, 'next': items.isEmpty ? since : items.last['changed_at']}));
        await req.response.close();
        return;
      }
      if (req.method == 'GET' && req.uri.path == '/v1/enrichment') {
        final since = req.uri.queryParameters['since'];
        pulls.add(since);
        final items = summaries.where((s) => since == null || (s['enriched_at'] as String).compareTo(since) >= 0).toList();
        req.response.statusCode = status;
        req.response.write(jsonEncode({'ok': true, 'items': items, 'next': items.isEmpty ? since : items.last['enriched_at']}));
        await req.response.close();
        return;
      }
      if (req.method == 'GET') {
        healthChecks++;
        auth.add(req.headers.value('authorization'));
        req.response.statusCode = status;
        req.response.write(jsonEncode({'ok': status == 200}));
        await req.response.close();
        return;
      }
      final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map<String, dynamic>;
      requests.add(body);
      auth.add(req.headers.value('authorization'));
      if (beforeReply != null) await beforeReply!();
      req.response.statusCode = status;
      req.response.headers.contentType = ContentType.json;
      final items = (body['items'] as List).cast<Map<String, dynamic>>();
      req.response.write(jsonEncode({
        'ok': status == 200,
        'results': [
          for (final i in items) {'type': i['type'], 'id': i['id'], 'seq': i['seq'], 'status': itemStatus(i)}
        ],
      }));
      await req.response.close();
    });
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    HttpOverrides.global = null; // the test binding stubs HTTP with 400s
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('omi-db');
    await DatabaseService.close();
    DatabaseService.pathOverride = '${tmp.path}/omi_local.db';
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    await SettingsService.init();
    SyncService.instance.resetForTest();
    SyncService.instance.isOnWifiOverride = null;
    SyncService.instance.audioUploadDir = () async => Directory('${tmp.path}/none');
    SyncService.instance.streamDir = () async => Directory('${tmp.path}/stream');
  });

  tearDown(() async {
    await DatabaseService.close();
    await tmp.delete(recursive: true);
  });

  group('outbox triggers', () {
    test('inserts, edits and deletes are queued once per item with rising seq', () async {
      await DatabaseService.saveConversation(convo('c1'));
      await DatabaseService.saveMemory(Memory(id: 'm1', content: 'likes tacos', category: 'fact', createdAt: t0));
      await DatabaseService.saveTask(Task(id: 't1', title: 'Book table', createdAt: t0));
      expect((await outbox()).map((r) => '${r['entity']}:${r['entity_id']}:${r['seq']}:${r['deleted']}'),
          ['conversation:c1:1:0', 'memory:m1:2:0', 'task:t1:3:0']);

      // Re-saving a conversation is INSERT OR REPLACE: must not look like a delete.
      await DatabaseService.saveConversation(convo('c1', title: 'Renamed'));
      await DatabaseService.updateMemory('m1', 'loves tacos');
      await DatabaseService.updateTaskCompletion('t1', true);
      await DatabaseService.deleteMemory('m1');

      final rows = await outbox();
      expect(rows.length, 3, reason: 'still one row per item');
      final byId = {for (final r in rows) r['entity_id']: r};
      expect(byId['c1']!['deleted'], 0);
      expect(byId['c1']!['seq'], 4);
      expect(byId['t1']!['seq'], 6);
      expect(byId['m1']!['deleted'], 1);
      expect(byId['m1']!['seq'], 7);
    });

    test('upgrading a v3 database queues existing rows, oldest first', () async {
      final path = DatabaseService.pathOverride!;
      final old = await databaseFactoryFfi.openDatabase(path,
          options: OpenDatabaseOptions(
            version: 3,
            onCreate: (db, _) async {
              await db.execute('CREATE TABLE conversations (id TEXT PRIMARY KEY, created_at INTEGER NOT NULL, title TEXT, summary TEXT, transcript TEXT)');
              await db.execute('CREATE TABLE chat_messages (id TEXT PRIMARY KEY, conversation_id TEXT, text TEXT NOT NULL, is_user INTEGER NOT NULL, created_at INTEGER NOT NULL)');
              await db.execute('CREATE TABLE memories (id TEXT PRIMARY KEY, content TEXT NOT NULL, category TEXT NOT NULL, created_at INTEGER NOT NULL, source_conversation_id TEXT)');
              await db.execute('CREATE TABLE tasks (id TEXT PRIMARY KEY, title TEXT NOT NULL, description TEXT, due_date INTEGER, created_at INTEGER NOT NULL, source_conversation_id TEXT, is_completed INTEGER NOT NULL DEFAULT 0)');
            },
          ));
      await old.insert('conversations', {'id': 'new', 'created_at': 2000, 'title': 'b', 'transcript': '[]'});
      await old.insert('conversations', {'id': 'old', 'created_at': 1000, 'title': 'a', 'transcript': '[]'});
      await old.insert('memories', {'id': 'm', 'content': 'x', 'category': 'fact', 'created_at': 1500});
      await old.close();

      final rows = await outbox(); // opening runs onUpgrade 3 → 4
      expect(rows.map((r) => '${r['entity_id']}:${r['seq']}'), ['old:1', 'new:2', 'm:3']);

      // and new writes keep counting up from there
      await DatabaseService.saveTask(Task(id: 't', title: 'y', createdAt: t0));
      expect((await outbox()).last['seq'], 4);
    });

    test('ack keeps a change made while the upload was in flight', () async {
      await DatabaseService.saveMemory(Memory(id: 'm1', content: 'v1', category: 'fact', createdAt: t0));
      final sent = await DatabaseService.pendingSync();
      await DatabaseService.updateMemory('m1', 'v2'); // happens mid-upload
      await DatabaseService.ackSync(sent);
      final rows = await outbox();
      expect(rows.single['entity_id'], 'm1');
      expect(rows.single['seq'], 2);
    });
  });

  // Opt-in: OMI_SYNC_URL=http://127.0.0.1:8099 OMI_SYNC_TOKEN=... flutter test test/sync_test.dart
  final realUrl = Platform.environment['OMI_SYNC_URL'];
  test('round trip against a real omi-sync server', () async {
    SettingsService.nasUrl = realUrl!;
    SettingsService.syncToken = Platform.environment['OMI_SYNC_TOKEN']!;
    await DatabaseService.saveConversation(convo('it-c1'));
    await DatabaseService.saveMemory(
        Memory(id: 'it-m1', content: 'likes tacos', category: 'preference', createdAt: t0, sourceConversationId: 'it-c1'));
    await DatabaseService.saveTask(Task(id: 'it-t1', title: 'Book table', createdAt: t0, dueDate: t0.add(const Duration(hours: 3))));
    expect(await SyncService.instance.syncNow(), isTrue);
    expect(SettingsService.lastSyncError, isEmpty, reason: 'server accepted every item');
    await DatabaseService.updateTaskCompletion('it-t1', true);
    await DatabaseService.deleteMemory('it-m1');
    expect(await SyncService.instance.syncNow(), isTrue);
    expect(SettingsService.lastSyncError, isEmpty);
    expect(await outbox(), isEmpty);
  }, skip: realUrl == null ? 'set OMI_SYNC_URL and OMI_SYNC_TOKEN to run' : false);

  group('sync worker', () {
    late FakeNas nas;

    setUp(() async {
      nas = FakeNas();
      await nas.start();
      SettingsService.nasUrl = '${nas.url}/';
      SettingsService.syncToken = 'secret-token';
    });

    tearDown(() => nas.server.close(force: true));

    test('sends the current state of each item and clears the outbox', () async {
      await DatabaseService.saveConversation(convo('c1'));
      await DatabaseService.saveTask(Task(id: 't1', title: 'Book table', createdAt: t0, isCompleted: true));
      await DatabaseService.saveMemory(Memory(id: 'm1', content: 'x', category: 'fact', createdAt: t0));
      await DatabaseService.deleteMemory('m1');

      expect(await SyncService.instance.syncNow(), isTrue);

      expect(nas.auth.single, 'Bearer secret-token');
      final body = nas.requests.single;
      expect(body['device_id'], SettingsService.syncDeviceId);
      final items = (body['items'] as List).cast<Map<String, dynamic>>();
      expect(items.map((i) => i['type']), ['conversation', 'task', 'memory']);

      final c = items[0]['record'] as Map<String, dynamic>;
      expect(c['created_at'], t0.millisecondsSinceEpoch);
      expect((c['segments'] as List).first, {'text': 'Want tacos?', 'speaker_id': 0, 'start': 10.0, 'end': 12.0, 'is_user': true});
      expect((items[1]['record'] as Map)['is_completed'], isTrue);
      expect(items[2]['deleted'], isTrue);
      expect(items[2].containsKey('record'), isFalse);

      expect(await outbox(), isEmpty);
      expect(SettingsService.lastSyncAt, isNotNull);
      expect(SettingsService.lastSyncError, isEmpty);
      expect(SyncService.instance.pendingCount, 0);
    });

    Map<String, dynamic> summary(String id, String at, {String status = 'done', String title = 'Tacos at noon'}) => {
          'id': id, 'hash': 'h', 'model': 'qwen3:8b', 'enriched_at': at, 'status': status,
          'meaningful': true, 'title': title, 'summary': 'They agreed on tacos.', 'category': 'social',
          'topics': ['lunch'], 'people': ['Sam'],
          'memories': [{'content': 'Sam likes tacos', 'category': 'preference'}],
          'tasks': [{'title': 'Book the taco place', 'due': '2026-12-05', 'details': ''}],
        };

    test('pulls NAS summaries into their own table; the conversation itself is untouched and not re-sent', () async {
      await DatabaseService.saveConversation(convo('c1', title: 'Conversation 2026-12-04 09:14'));
      await DatabaseService.saveConversation(convo('c2'));
      nas.summaries.addAll([summary('c1', '2026-12-05T10:00:00.000Z'), summary('c2', '2026-12-05T10:01:00.000Z', title: 'Other')]);
      var refreshed = 0;
      SyncService.instance.onSummaries = () => refreshed++;

      expect(await SyncService.instance.syncNow(), isTrue);
      expect(nas.pulls, [null]);
      expect(refreshed, 1);
      expect(await outbox(), isEmpty, reason: 'summaries never go back to the NAS');

      final c1 = (await DatabaseService.getConversation('c1'))!;
      expect(c1.title, 'Conversation 2026-12-04 09:14', reason: 'stored title unchanged');
      expect(c1.displayTitle, 'Tacos at noon', reason: 'placeholder replaced for display');
      expect(c1.displaySummary, 'Agreed on tacos.', reason: "the app's own summary wins");
      expect(c1.ai!.tasks.single.due, '2026-12-05');
      final c2 = (await DatabaseService.getConversation('c2'))!;
      expect(c2.displayTitle, 'Lunch plans', reason: 'a real title is kept');
      expect((await DatabaseService.getConversations()).where((c) => c.ai != null).length, 2);

      // Next pull starts at the cursor; an unchanged re-send changes nothing.
      expect(await SyncService.instance.syncNow(), isTrue);
      expect(nas.pulls.last, '2026-12-05T10:01:00.000Z');
      expect(refreshed, 1);

      // Redone as "skipped" (e.g. the transcript shrank): the old summary goes away.
      nas.summaries.add(summary('c1', '2026-12-05T11:00:00.000Z', status: 'skipped'));
      expect(await SyncService.instance.syncNow(), isTrue);
      expect((await DatabaseService.getConversation('c1'))!.ai, isNull);
      expect(refreshed, 2);

      await DatabaseService.deleteConversation('c2');
      final db = await DatabaseService.database;
      expect(await db.query('conversation_ai', where: 'id = ?', whereArgs: ['c2']), isEmpty);
    });

    test('a wrong token keeps everything queued and backs off', () async {
      nas.status = 401;
      await DatabaseService.saveMemory(Memory(id: 'm1', content: 'x', category: 'fact', createdAt: t0));
      expect(await SyncService.instance.syncNow(), isFalse);
      expect(SettingsService.lastSyncError, 'NAS rejected the token');
      expect((await outbox()).length, 1);
      expect(SyncService.instance.retryAfter, isNotNull);

      // Automatic retries wait for the backoff; Sync now does not.
      expect(await SyncService.instance.syncNow(), isFalse);
      expect(nas.requests.length, 1);
      nas.status = 200;
      expect(await SyncService.instance.syncNow(manual: true), isTrue);
      expect(await outbox(), isEmpty);
    });

    test('items the NAS rejects are dropped and reported, not retried forever', () async {
      nas.itemStatus = (i) => i['id'] == 'bad' ? 'invalid' : 'applied';
      await DatabaseService.saveMemory(Memory(id: 'bad', content: 'x', category: 'fact', createdAt: t0));
      await DatabaseService.saveMemory(Memory(id: 'ok', content: 'y', category: 'fact', createdAt: t0));
      expect(await SyncService.instance.syncNow(), isTrue);
      expect(await outbox(), isEmpty);
      expect(SettingsService.lastSyncError, '1 item(s) rejected by the NAS');
    });

    test('an edit during the upload is sent in the next round', () async {
      await DatabaseService.saveMemory(Memory(id: 'm1', content: 'v1', category: 'fact', createdAt: t0));
      var first = true;
      nas.beforeReply = () async {
        if (first) {
          first = false;
          await DatabaseService.updateMemory('m1', 'v2');
        }
      };
      expect(await SyncService.instance.syncNow(), isTrue);
      expect(nas.requests.length, 2);
      final second = (nas.requests[1]['items'] as List).single as Map<String, dynamic>;
      expect((second['record'] as Map)['content'], 'v2');
      expect(await outbox(), isEmpty);
    });

    test('Wi-Fi only skips syncing on cellular', () async {
      SettingsService.syncWifiOnly = true;
      SyncService.instance.isOnWifiOverride = () async => false;
      await DatabaseService.saveMemory(Memory(id: 'm1', content: 'x', category: 'fact', createdAt: t0));
      expect(await SyncService.instance.syncNow(manual: true), isFalse);
      expect(nas.requests, isEmpty);
      expect(SettingsService.lastSyncError, contains('Wi-Fi'));
      SyncService.instance.isOnWifiOverride = () async => true;
      expect(await SyncService.instance.syncNow(manual: true), isTrue);
    });

    test('large backlogs go in several batches', () async {
      for (var i = 0; i < 230; i++) {
        await DatabaseService.saveMemory(Memory(id: 'm$i', content: 'fact $i', category: 'fact', createdAt: t0));
      }
      expect(await SyncService.instance.syncNow(), isTrue);
      expect(nas.requests.map((r) => (r['items'] as List).length), [100, 100, 30]);
      expect(await outbox(), isEmpty);
    });

    test('queued offline audio is uploaded and removed only after the NAS confirms', () async {
      final up = Directory('${tmp.path}/upload')..createSync();
      SyncService.instance.audioUploadDir = () async => up;
      File('${up.path}/conv-1__0.ogg').writeAsBytesSync([0x4f, 0x67, 0x67, 0x53, 1, 2, 3]);
      File('${up.path}/conv-1__1000.ogg').writeAsBytesSync([0x4f, 0x67, 0x67, 0x53]);

      nas.status = 500;
      expect(await SyncService.instance.syncNow(manual: true), isFalse);
      expect(up.listSync().length, 2, reason: 'kept for retry');

      nas.status = 200;
      expect(await SyncService.instance.syncNow(manual: true), isTrue);
      expect(nas.uploads, {'/v1/audio/conv-1/0.ogg': 7, '/v1/audio/conv-1/1000.ogg': 4});
      expect(up.listSync(), isEmpty);
      expect(SyncService.instance.pendingAudio, 0);
      SyncService.instance.audioUploadDir = () async => Directory('${tmp.path}/none');
    });

    test('with nothing queued it still checks the NAS answers', () async {
      expect(await SyncService.instance.syncNow(), isTrue);
      expect(nas.healthChecks, 1);
      expect(nas.requests, isEmpty);
      expect(SettingsService.lastSyncAt, isNotNull);

      SettingsService.lastSyncAt = null;
      nas.status = 401;
      expect(await SyncService.instance.syncNow(manual: true), isFalse);
      expect(SettingsService.lastSyncAt, isNull, reason: 'no "last synced" without reaching the NAS');
      expect(SettingsService.lastSyncError, 'NAS rejected the token');
    });

    test('an unreachable NAS is reported, not shown as synced', () async {
      SettingsService.nasUrl = 'http://127.0.0.1:1'; // nothing listens there
      expect(await SyncService.instance.syncNow(manual: true), isFalse);
      expect(SettingsService.lastSyncAt, isNull);
      expect(SettingsService.lastSyncError, isNotEmpty);
    });

    test('does nothing until both address and token are set', () async {
      SettingsService.syncToken = '';
      await DatabaseService.saveMemory(Memory(id: 'm1', content: 'x', category: 'fact', createdAt: t0));
      expect(await SyncService.instance.syncNow(manual: true), isFalse);
      expect(nas.requests, isEmpty);
    });

    test('home mode: relayed audio goes up oldest first, home conversations come down', () async {
      final dir = Directory('${tmp.path}/stream');
      final frame = Uint8List(40)..[0] = 23 << 3;
      await queueChunk(dir, 'A0:8A', 1765000030000, [frame]);
      await queueChunk(dir, 'A0:8A', 1765000000000, [frame, frame]);
      nas.homeConversations.add({
        'id': 'h1',
        'deleted': false,
        'changed_at': '2026-12-05T20:01:00.000Z',
        'record': {
          'id': 'h1',
          'created_at': t0.millisecondsSinceEpoch,
          'title': null,
          'summary': null,
          'segments': [
            {'text': 'Want tacos?', 'speaker_id': 0, 'start': 0, 'end': 1.5, 'is_user': false},
          ],
        },
      });
      var reloads = 0;
      SyncService.instance.onSummaries = () => reloads++;

      expect(await SyncService.instance.syncNow(), isTrue);
      expect(nas.uploads.keys, ['/v1/stream/A08A/1765000000000.ogg', '/v1/stream/A08A/1765000030000.ogg']);
      expect(dir.listSync(), isEmpty, reason: 'uploaded chunks are deleted');
      final c = (await DatabaseService.getConversation('h1'))!;
      expect(c.segments.single.text, 'Want tacos?');
      expect(await outbox(), isEmpty, reason: 'home conversations do not go back up');
      expect(reloads, 1);

      // Pulled again (the cursor is inclusive): unchanged, so no reload.
      await SyncService.instance.syncNow();
      expect(reloads, 1);

      // Deleted on the NAS side (merged into another conversation).
      nas.homeConversations[0] = {'id': 'h1', 'deleted': true, 'changed_at': '2026-12-05T20:05:00.000Z', 'record': null};
      await SyncService.instance.syncNow();
      expect(await DatabaseService.getConversation('h1'), isNull);
      expect(reloads, 2);
    });

    test('home mode: chunks wait while the NAS is away', () async {
      final dir = Directory('${tmp.path}/stream');
      await queueChunk(dir, 'A08A', 1765000000000, [Uint8List(40)..[0] = 23 << 3]);
      nas.status = 500;
      await SyncService.instance.uploadStream();
      expect(dir.listSync().length, 1);
      expect(SyncService.instance.pendingStream, 1);
    });
  });
}
