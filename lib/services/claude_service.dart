/// Voice conversations with Claude (Anthropic Messages API, raw HTTP: Dart has
/// no official Anthropic SDK). Only what is said after a pendant triple tap is
/// sent; ordinary recordings never go to Anthropic.
library;

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'settings_service.dart';

const claudeModel = 'claude-sonnet-5-5';
const _endpoint = 'https://api.anthropic.com/v1/messages';
const _apiVersion = '2026-10-21';
// Lets the API retry a declined request on another model inside the same call.
const _fallbackBeta = 'server-side-fallback-2026-07-01';

const claudeVoiceSystem = '''
You are Claude, talking with Zach by voice through a pendant microphone. His words reach you through on-device speech recognition, so expect misheard words and missing punctuation; work out what he most likely meant, and ask briefly if it matters.
Your reply is read aloud by text-to-speech. Write plain spoken sentences: no markdown, lists, headings, emoji, URLs or code. Keep it short, usually one to three sentences, unless he asks for more detail. Say numbers, times and units the way a person would say them.
You can't see his screen, set reminders or look things up yet; if he asks, say so in one sentence.''';

class ClaudeException implements Exception {
  final String message;
  const ClaudeException(this.message);
  @override
  String toString() => message;
}

/// The request body for one turn. [messages] is the whole conversation so far,
/// assistant turns exactly as the API returned them.
Map<String, dynamic> claudeRequest(List<Map<String, dynamic>> messages,
        {DateTime? now, int maxTokens = 2048}) =>
    {
      'model': claudeModel,
      // Spoken replies are short by design; this only caps a runaway answer.
      'max_tokens': maxTokens,
      // The API knows nothing about the moment it's asked in; the phone does.
      'system': '$claudeVoiceSystem\n${claudeNowLine(now ?? DateTime.now())}',
      // Low effort answers conversational questions quickly.
      'output_config': {'effort': 'low'},
      'fallbacks': 'default',
      'messages': messages,
    };

const _weekdays = ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday'];
const _months = ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September',
    'October', 'November', 'December'];

/// "It is now Saturday, December 5, 2026, 4:12 PM (CST, UTC-6)."
String claudeNowLine(DateTime now) {
  final h = now.hour % 12 == 0 ? 12 : now.hour % 12;
  final m = now.minute.toString().padLeft(2, '0');
  final off = now.timeZoneOffset;
  final offH = off.inMinutes ~/ 60, offM = (off.inMinutes % 60).abs();
  final utc = 'UTC${off.isNegative ? '-' : '+'}${offH.abs()}${offM == 0 ? '' : ':${offM.toString().padLeft(2, '0')}'}';
  return 'It is now ${_weekdays[now.weekday - 1]}, ${_months[now.month - 1]} ${now.day}, ${now.year}, '
      '$h:$m ${now.hour < 12 ? 'AM' : 'PM'} (${now.timeZoneName}, $utc).';
}

/// The text to speak from a Messages API response.
String claudeReplyText(Map<String, dynamic> response) {
  if (response['stop_reason'] == 'refusal') {
    return "Sorry, I can't help with that one.";
  }
  final content = (response['content'] as List?) ?? const [];
  final text = [
    for (final b in content)
      if (b is Map && b['type'] == 'text') (b['text'] as String? ?? '').trim(),
  ].where((t) => t.isNotEmpty).join(' ');
  return text;
}

/// One spoken conversation: keeps the history so follow-up questions work.
class ClaudeTalk {
  ClaudeTalk({http.Client? client, String? apiKey})
      : _client = client ?? http.Client(),
        _apiKey = apiKey ?? SettingsService.claudeApiKey;

  final http.Client _client;
  final String _apiKey;
  final List<Map<String, dynamic>> messages = [];

  /// Sends what was said and returns Claude's spoken reply.
  Future<String> say(String text) async {
    if (_apiKey.isEmpty) throw const ClaudeException('Add a Claude API key in Settings first.');
    messages.add({'role': 'user', 'content': text});
    try {
      final response = await _post(claudeRequest(messages));
      // The assistant turn goes back unchanged (thinking blocks included) so
      // the next request continues the same conversation.
      messages.add({'role': 'assistant', 'content': response['content']});
      final reply = claudeReplyText(response);
      return reply.isEmpty ? "I don't have an answer for that." : reply;
    } catch (_) {
      messages.removeLast(); // keep user/assistant turns alternating
      rethrow;
    }
  }

  Future<Map<String, dynamic>> _post(Map<String, dynamic> body) async {
    final http.Response res;
    try {
      res = await _client
          .post(
            Uri.parse(_endpoint),
            headers: {
              'content-type': 'application/json',
              'x-api-key': _apiKey,
              'anthropic-version': _apiVersion,
              'anthropic-beta': _fallbackBeta,
            },
            body: jsonEncode(body),
          )
          .timeout(const Duration(seconds: 60));
    } catch (e) {
      throw ClaudeException("Couldn't reach Claude: $e");
    }
    final decoded = _json(res.body);
    if (res.statusCode == 200 && decoded != null) return decoded;
    final err = decoded?['error'];
    final detail = err is Map ? err['message'] : null;
    throw ClaudeException(switch (res.statusCode) {
      401 => 'Claude rejected the API key.',
      429 => 'Claude is rate limiting requests; try again shortly.',
      529 => 'Claude is overloaded right now.',
      _ => 'Claude answered HTTP ${res.statusCode}${detail != null ? ': $detail' : ''}',
    });
  }

  static Map<String, dynamic>? _json(String body) {
    try {
      final v = jsonDecode(body);
      return v is Map<String, dynamic> ? v : null;
    } catch (_) {
      return null;
    }
  }

  void close() => _client.close();
}

/// Groups pendant button events that arrive close together into one gesture.
/// The firmware reports a single tap (1) and a double tap (2) but no triple,
/// so three quick taps arrive as 2+1 or 1+2: their taps are added up once no
/// further event comes for [window].
class TapCounter {
  TapCounter(this.onGesture, {this.window = const Duration(milliseconds: 700)});

  final void Function(int taps) onGesture;
  final Duration window;
  int _taps = 0;
  Timer? _timer;

  void add(int taps) {
    _taps += taps;
    _timer?.cancel();
    _timer = Timer(window, () {
      final n = _taps;
      _taps = 0;
      onGesture(n);
    });
  }

  void dispose() => _timer?.cancel();
}
