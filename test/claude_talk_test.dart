import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:omi_local/services/claude_service.dart';

void main() {
  test('request uses Sonnet 5.5, low effort, server fallbacks and the voice prompt', () {
    final body = claudeRequest([
      {'role': 'user', 'content': 'hi'},
    ]);
    expect(body['model'], 'claude-sonnet-5-5');
    expect(body['output_config'], {'effort': 'low'});
    expect(body['fallbacks'], 'default');
    expect(body['system'], contains('read aloud'));
    expect(body.containsKey('thinking'), isFalse);
  });

  test('the system prompt says when it is', () {
    final line = claudeNowLine(DateTime(2026, 12, 5, 16, 7));
    expect(line, startsWith('It is now Saturday, December 5, 2026, 4:07 PM ('));
    expect(claudeNowLine(DateTime(2026, 12, 6, 0, 30)), contains('Sunday, December 6, 2026, 12:30 AM'));
    final body = claudeRequest([], now: DateTime(2026, 12, 5, 9, 0));
    expect(body['system'], contains('Saturday, December 5, 2026, 9:00 AM'));
  });

  test('reply text joins text blocks and skips thinking and fallback blocks', () {
    expect(
      claudeReplyText({
        'stop_reason': 'end_turn',
        'content': [
          {'type': 'thinking', 'thinking': '', 'signature': 'x'},
          {'type': 'text', 'text': 'It is '},
          {'type': 'text', 'text': 'sunny.'},
        ],
      }),
      'It is sunny.',
    );
    expect(claudeReplyText({'stop_reason': 'refusal', 'content': []}), contains("can't help"));
  });

  test('a talk keeps history, sends headers, and drops a failed turn', () async {
    final sent = <Map<String, dynamic>>[];
    var fail = false;
    final client = MockClient((req) async {
      expect(req.headers['x-api-key'], 'test-key');
      expect(req.headers['anthropic-version'], '2026-10-21');
      expect(req.headers['anthropic-beta'], 'server-side-fallback-2026-07-01');
      sent.add(jsonDecode(req.body) as Map<String, dynamic>);
      if (fail) return http.Response(jsonEncode({'error': {'message': 'overloaded'}}), 529);
      return http.Response(
          jsonEncode({
            'stop_reason': 'end_turn',
            'content': [
              {'type': 'text', 'text': 'Reply ${sent.length}'},
            ],
          }),
          200);
    });
    final talk = ClaudeTalk(client: client, apiKey: 'test-key');
    expect(await talk.say('first'), 'Reply 1');
    expect(await talk.say('second'), 'Reply 2');
    expect((sent[1]['messages'] as List).length, 3);
    expect(sent[1]['messages'][1]['content'][0]['text'], 'Reply 1');
    fail = true;
    await expectLater(talk.say('third'), throwsA(isA<ClaudeException>()));
    expect(talk.messages.length, 4, reason: 'the failed question is not kept');
  });

  test('taps close together add up to one gesture', () async {
    final gestures = <int>[];
    final c = TapCounter(gestures.add, window: const Duration(milliseconds: 40));
    c.add(2);
    c.add(1); // three taps
    await Future.delayed(const Duration(milliseconds: 80));
    c.add(1); // a single tap on its own
    await Future.delayed(const Duration(milliseconds: 80));
    c.add(1);
    c.add(2);
    await Future.delayed(const Duration(milliseconds: 80));
    expect(gestures, [3, 1, 3]);
  });
}
