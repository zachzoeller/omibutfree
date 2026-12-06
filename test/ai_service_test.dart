import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:omi_local/services/ai_service.dart';
import 'package:omi_local/services/model_downloader.dart';
import 'package:omi_local/services/settings_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A throwaway local HTTP server; [handler] decides each response.
class FakeServer {
  late HttpServer _server;
  final List<Map<String, dynamic>> bodies = [];
  final List<String?> authHeaders = [];
  late Future<void> Function(HttpRequest req, Map<String, dynamic>? body) handler;

  String get baseUrl => 'http://127.0.0.1:${_server.port}/v1';

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen((req) async {
      final raw = await utf8.decoder.bind(req).join();
      final body = raw.isEmpty ? null : jsonDecode(raw) as Map<String, dynamic>;
      if (body != null) bodies.add(body);
      authHeaders.add(req.headers.value('authorization'));
      await handler(req, body);
      await req.response.close();
    });
  }

  Future<void> stop() => _server.close(force: true);
}

void reply(HttpRequest req, String content) {
  req.response.headers.contentType = ContentType.json;
  req.response.write(jsonEncode({
    'choices': [
      {'message': {'role': 'assistant', 'content': content}}
    ],
    'usage': {'prompt_tokens': 10, 'completion_tokens': 5},
  }));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // The test binding stubs all HTTP with 400s; these tests need real sockets.
  setUpAll(() => HttpOverrides.global = null);
  late FakeServer server;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    await SettingsService.init();
    server = FakeServer();
    await server.start();
  });

  tearDown(() => server.stop());

  test('summary parses JSON wrapped in <think> and code fences', () async {
    server.handler = (req, body) async => reply(req, '''<think>let me see</think>
```json
{"title": "Lunch plan", "summary": "Agreed on tacos.", "memories": ["User likes tacos"], "tasks": []}
```''');
    final ai = AiService(baseUrl: server.baseUrl, model: 'qwen3:8b', apiKey: '');
    final result = await ai.summarizeConversation('we should get tacos');
    expect(result['title'], 'Lunch plan');
    expect(result['memories'], ['User likes tacos']);
    expect(server.bodies.single['response_format'], {'type': 'json_object'});
  });

  test('retries without response_format when the server rejects it', () async {
    server.handler = (req, body) async {
      if (body!.containsKey('response_format')) {
        req.response.statusCode = 400;
        req.response.write('{"error":"response_format not supported"}');
      } else {
        reply(req, '{"title": "Retry worked", "summary": "", "memories": [], "tasks": []}');
      }
    };
    final ai = AiService(baseUrl: server.baseUrl, model: 'm', apiKey: '');
    final result = await ai.summarizeConversation('hello');
    expect(result['title'], 'Retry worked');
    expect(server.bodies.length, 2);
    expect(server.bodies.last.containsKey('response_format'), isFalse);
  });

  test('sends Authorization only when a key is set', () async {
    server.handler = (req, body) async => reply(req, 'hi');
    await AiService(baseUrl: server.baseUrl, model: 'm', apiKey: '').chat(userMessage: 'a');
    await AiService(baseUrl: server.baseUrl, model: 'm', apiKey: 'sk-test').chat(userMessage: 'b');
    expect(server.authHeaders, [null, 'Bearer sk-test']);
  });

  test('chat strips reasoning blocks', () async {
    server.handler = (req, body) async => reply(req, '<think>hmm</think>\n\nParis.');
    final answer = await AiService(baseUrl: server.baseUrl, model: 'm', apiKey: '')
        .chat(userMessage: 'capital of France?');
    expect(answer, 'Paris.');
  });

  test('reminder extraction: title and local due time from the AI server', () async {
    server.handler = (req, body) async {
      final sys = (body!['messages'] as List).first['content'] as String;
      expect(sys, contains('Friday 2026-12-04 14:00'));
      reply(req, '<think>tomorrow is Saturday</think>{"title": "Call Sam", "due": "2026-12-05T15:00"}');
    };
    final r = await AiService(baseUrl: server.baseUrl, model: 'm', apiKey: '')
        .extractReminder('REMIND ME TO CALL SAM TOMORROW AT THREE', DateTime(2026, 12, 4, 14));
    expect(r!.title, 'Call Sam');
    expect(r.due, DateTime(2026, 12, 5, 15));
  });

  test('reminder extraction: a past time or junk is ignored (the phone parser decides)', () async {
    server.handler = (req, body) async => reply(req, '{"title": "Call Sam", "due": "2020-01-01T09:00"}');
    final ai = AiService(baseUrl: server.baseUrl, model: 'm', apiKey: '');
    final r = await ai.extractReminder('call sam', DateTime(2026, 12, 4, 14));
    expect(r!.due, isNull);
    server.handler = (req, body) async => reply(req, 'I cannot help with that');
    expect(await ai.extractReminder('call sam', DateTime(2026, 12, 4, 14)), isNull);
    expect(await AiService(baseUrl: 'http://127.0.0.1:1/v1', model: 'm', apiKey: '')
        .extractReminder('call sam', DateTime(2026, 12, 4, 14)), isNull, reason: 'server unreachable');
  });

  test('settings trim trailing slashes and gate AI on url + model', () {
    expect(SettingsService.hasAiServer, isFalse);
    SettingsService.aiBaseUrl = ' http://100.64.0.2:11434/v1/ ';
    expect(SettingsService.aiBaseUrl, 'http://100.64.0.2:11434/v1');
    expect(SettingsService.hasAiServer, isFalse);
    SettingsService.aiModel = 'qwen3:8b';
    expect(SettingsService.hasAiServer, isTrue);
  });

  test('recording needs only transcription, not an AI server', () {
    expect(SettingsService.transcriptionMode, 'home');
    expect(SettingsService.canRecord, isTrue, reason: 'without NAS sync, home mode falls back to Kroko');
    expect(SettingsService.hasAiServer, isFalse);
  });

  test('legacy OpenAI settings migrate to the AI server', () async {
    SharedPreferences.setMockInitialValues({
      'openai_api_key': 'sk-old',
      'openai_model': 'gpt-4.1-mini',
      'icloud_backup_enabled': true,
    });
    await SettingsService.init();
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('openai_api_key'), isNull);
    expect(prefs.getBool('icloud_backup_enabled'), isNull);
    expect(await const FlutterSecureStorage().read(key: 'ai_api_key'), 'sk-old');
    expect(SettingsService.aiApiKey, 'sk-old');
    expect(SettingsService.aiBaseUrl, SettingsService.openaiBaseUrl);
    expect(SettingsService.aiModel, 'gpt-4.1-mini');
  });

  test('API keys are written to the Keychain, never to preferences', () async {
    SettingsService.deepgramApiKey = ' dg-secret ';
    await Future<void>.delayed(Duration.zero);
    expect(await const FlutterSecureStorage().read(key: 'deepgram_api_key'), 'dg-secret');
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getKeys().where((k) => (prefs.get(k)?.toString() ?? '').contains('secret')), isEmpty);
    // And they survive an app restart.
    await SettingsService.init();
    expect(SettingsService.deepgramApiKey, 'dg-secret');
  });

  // Opt-in: ASR_MODEL_DIR=<folder holding the real .tar.bz2 files> flutter test
  final realModels = Platform.environment['ASR_MODEL_DIR'];
  test('real model archive verifies and extracts to the expected layout', () async {
    const name = 'sherpa-onnx-whisper-tiny';
    final archive = File('$realModels/$name.tar.bz2');
    server.handler = (req, body) async => await req.response.addStream(archive.openRead());
    SettingsService.modelMirrorUrl = server.baseUrl;
    final root = await Directory.systemTemp.createTemp('models');
    await ModelDownloader.download(modelName: name, modelsRoot: root.path);
    // The paths WhisperService loads from:
    for (final f in ['tiny-encoder.onnx', 'tiny-decoder.onnx', 'tiny-tokens.txt']) {
      expect(File('${root.path}/$name/$f').existsSync(), isTrue, reason: f);
    }
    expect(root.listSync().map((e) => e.path.split('/').last), [name]);
    await root.delete(recursive: true);
  }, skip: realModels == null ? 'set ASR_MODEL_DIR to run' : false, timeout: const Timeout(Duration(minutes: 5)));

  test('two downloads of the same model at once share one request', () async {
    var requests = 0;
    server.handler = (req, body) async {
      requests++;
      await Future<void>.delayed(const Duration(milliseconds: 200));
      req.response.add(utf8.encode('not the real model'));
    };
    SettingsService.modelMirrorUrl = server.baseUrl;
    final root = await Directory.systemTemp.createTemp('models');
    const name = 'sherpa-onnx-whisper-tiny';
    final a = ModelDownloader.download(modelName: name, modelsRoot: root.path);
    final b = ModelDownloader.download(modelName: name, modelsRoot: root.path);
    await expectLater(a, throwsA(isA<Exception>()));
    await expectLater(b, throwsA(isA<Exception>()));
    expect(requests, 1);
    expect(root.listSync(), isEmpty);
    await root.delete(recursive: true);
  });

  test('leftovers from an interrupted download are removed, the model is kept', () async {
    final root = await Directory.systemTemp.createTemp('models');
    const name = 'sherpa-onnx-whisper-tiny';
    File('${root.path}/$name/tiny-encoder.onnx').createSync(recursive: true);
    File('${root.path}/$name.tar.bz2').writeAsStringSync('partial');
    File('${root.path}/$name.tar.bz2.part').writeAsStringSync('partial');
    File('${root.path}/.staging-$name/$name/x').createSync(recursive: true);
    await ModelDownloader.cleanLeftovers(root.path);
    expect(root.listSync().map((e) => e.path.split('/').last), [name]);
    expect(File('${root.path}/$name/tiny-encoder.onnx').existsSync(), isTrue);
    await root.delete(recursive: true);
  });

  test('model download with the wrong checksum is rejected and not installed', () async {
    server.handler = (req, body) async => req.response.add(utf8.encode('not the real model'));
    SettingsService.modelMirrorUrl = server.baseUrl;
    final root = await Directory.systemTemp.createTemp('models');
    const name = 'sherpa-onnx-whisper-tiny';
    await expectLater(
      ModelDownloader.download(modelName: name, modelsRoot: root.path),
      throwsA(predicate((e) => e.toString().contains('Checksum mismatch'))),
    );
    expect(Directory('${root.path}/$name').existsSync(), isFalse);
    expect(root.listSync(), isEmpty, reason: 'partial files are cleaned up');
    await root.delete(recursive: true);
  });
}
