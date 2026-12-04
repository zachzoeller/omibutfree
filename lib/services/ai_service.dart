/// Chat client for any OpenAI-compatible server: Ollama, LM Studio,
/// llama.cpp server, vLLM, or OpenAI itself. The base URL, model and optional
/// key come from Settings; nothing is hardcoded to a third party.
import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'settings_service.dart';

class AiService {
  final String baseUrl;
  final String model;
  final String apiKey;

  /// Local models on a laptop can take a while on long transcripts.
  static const Duration requestTimeout = Duration(seconds: 120);

  AiService({String? baseUrl, String? model, String? apiKey})
      : baseUrl = baseUrl ?? SettingsService.aiBaseUrl,
        model = model ?? SettingsService.aiModel,
        apiKey = apiKey ?? SettingsService.aiApiKey;

  /// Built from current settings, or null when no AI server is configured.
  static AiService? fromSettings() =>
      SettingsService.hasAiServer ? AiService() : null;

  Map<String, String> get _headers => {
        'Content-Type': 'application/json',
        if (apiKey.isNotEmpty) 'Authorization': 'Bearer $apiKey',
      };

  Uri get _chatUri => Uri.parse('$baseUrl/chat/completions');

  /// Lists the server's models. Used by the "Test connection" button.
  static Future<List<String>> listModels({
    required String baseUrl,
    String apiKey = '',
  }) async {
    final response = await http
        .get(
          Uri.parse('$baseUrl/models'),
          headers: {if (apiKey.isNotEmpty) 'Authorization': 'Bearer $apiKey'},
        )
        .timeout(const Duration(seconds: 10));
    if (response.statusCode != 200) {
      throw Exception('HTTP ${response.statusCode}');
    }
    final data = (jsonDecode(response.body)['data'] as List?) ?? [];
    return data.map((m) => m['id'].toString()).toList()..sort();
  }

  Future<Map<String, dynamic>> _post(Map<String, dynamic> body) async {
    final response = await http
        .post(_chatUri, headers: _headers, body: jsonEncode(body))
        .timeout(requestTimeout);
    if (response.statusCode != 200) {
      debugPrint('AI server error: ${response.statusCode} ${response.body}');
      throw AiServerException(response.statusCode);
    }
    final json = jsonDecode(utf8.decode(response.bodyBytes)) as Map<String, dynamic>;
    final usage = json['usage'];
    if (usage != null) {
      SettingsService.addOpenAIUsage(
        usage['prompt_tokens'] ?? 0,
        usage['completion_tokens'] ?? 0,
      );
    }
    return json;
  }

  static String _content(Map<String, dynamic> json) =>
      _stripThinking(json['choices']?[0]?['message']?['content']?.toString() ?? '');

  /// Reasoning models (qwen3, deepseek-r1...) can prefix a <think> block.
  static String _stripThinking(String text) =>
      text.replaceAll(RegExp(r'<think>[\s\S]*?</think>'), '').trim();

  /// Local models sometimes wrap JSON in ``` fences or add prose around it.
  static Map<String, dynamic>? _parseJsonObject(String text) {
    try {
      return jsonDecode(text) as Map<String, dynamic>;
    } catch (_) {}
    final start = text.indexOf('{');
    final end = text.lastIndexOf('}');
    if (start >= 0 && end > start) {
      try {
        return jsonDecode(text.substring(start, end + 1)) as Map<String, dynamic>;
      } catch (_) {}
    }
    return null;
  }

  /// Chat using conversation context
  Future<String> chat({
    required String userMessage,
    String? conversationContext,
  }) async {
    String systemPrompt =
        'You are a helpful AI assistant. You have access to the user\'s conversation history and memories.';

    if (conversationContext != null && conversationContext.isNotEmpty) {
      systemPrompt += '''

Here is the user's recent conversation history for context:

$conversationContext

Use this context to provide personalized and relevant responses. Reference specific conversations when appropriate.''';
    }

    try {
      final json = await _post({
        'model': model,
        'messages': [
          {'role': 'system', 'content': systemPrompt},
          {'role': 'user', 'content': userMessage},
        ],
        'max_tokens': 1000,
      });
      final content = _content(json);
      return content.isEmpty ? 'No response generated' : content;
    } catch (e) {
      debugPrint('AI chat error: $e');
      rethrow;
    }
  }

  static const Map<String, dynamic> _emptySummary = {
    'title': 'Untitled Conversation',
    'summary': '',
    'memories': <String>[],
    'tasks': [],
  };

  /// Generate a title, summary, extract memories and tasks from a conversation
  Future<Map<String, dynamic>> summarizeConversation(String transcript, {DateTime? currentTime}) async {
    final now = currentTime ?? DateTime.now();
    final timeContext = 'Current date/time: ${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')} ${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}';

    final messages = [
      {
        'role': 'system',
        'content': '''You analyze conversations and extract key information.
$timeContext

Respond with JSON only:
{
  "title": "short descriptive title",
  "summary": "brief 1-2 sentence summary",
  "memories": ["important fact 1", "important fact 2"],
  "tasks": [
    {"title": "task description", "due_date": "2024-12-12T18:00:00"}
  ]
}

For memories, extract ONLY important facts worth remembering long-term, such as:
- Names (e.g., "User's name is Karsten")
- Preferences (e.g., "User prefers tea over coffee")
- Personal details (e.g., "User works as a software engineer")

For tasks, extract actionable items mentioned:
- Things the user needs to do (e.g., "I have to write my essay tonight" → task with due_date tonight around 6pm)
- Appointments or deadlines mentioned
- Use ISO 8601 format for due_date (or null if no time mentioned)
- Infer reasonable times: "tonight" = 6pm today, "tomorrow morning" = 9am tomorrow

If there are no notable facts/tasks, return empty arrays.
Keep each item as a short, clear statement.'''
      },
      {'role': 'user', 'content': 'Analyze this conversation:\n\n$transcript'},
    ];

    try {
      Map<String, dynamic> json;
      try {
        json = await _post({
          'model': model,
          'messages': messages,
          'max_tokens': 700,
          'response_format': {'type': 'json_object'},
        });
      } on AiServerException catch (e) {
        // Some servers reject response_format; the prompt already asks for JSON.
        if (e.statusCode != 400 && e.statusCode != 422) rethrow;
        json = await _post({'model': model, 'messages': messages, 'max_tokens': 700});
      }

      final parsed = _parseJsonObject(_content(json));
      if (parsed == null) return Map.of(_emptySummary);
      return {
        'title': parsed['title'] ?? 'Untitled Conversation',
        'summary': parsed['summary'] ?? '',
        'memories': (parsed['memories'] as List?)?.map((m) => m.toString()).toList() ?? <String>[],
        'tasks': parsed['tasks'] ?? [],
      };
    } catch (e) {
      debugPrint('AI summarize error: $e');
      return Map.of(_emptySummary);
    }
  }
}

extension ReminderExtraction on AiService {
  /// Asks the AI server for a reminder's title and due time. Returns null if
  /// the server can't be reached or answers with nothing usable; the caller
  /// then uses the on-phone parser.
  Future<({String title, DateTime? due})?> extractReminder(String spoken, DateTime now,
      {Duration timeout = const Duration(seconds: 15)}) async {
    String two(int n) => n.toString().padLeft(2, '0');
    const days = ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday'];
    final nowText = '${days[now.weekday - 1]} ${now.year}-${two(now.month)}-${two(now.day)} ${two(now.hour)}:${two(now.minute)}';
    final messages = [
      {
        'role': 'system',
        'content': '''You turn a spoken reminder into JSON. The current local date and time is $nowText.
Respond with JSON only: {"title": "...", "due": "YYYY-MM-DDTHH:MM" or null}
- title: the thing to do, short, starting with a verb, without the time words or "remind me to".
- due: local time. Resolve "tomorrow", weekdays, "in 20 minutes", "tonight" (20:00), "this evening" (18:00).
  A day without a time means 09:00. A bare hour from 1 to 6 means PM. null if no time or day is said.
- The text comes from speech recognition and may be all caps or misspelled.'''
      },
      {'role': 'user', 'content': spoken},
    ];
    try {
      Map<String, dynamic> json;
      try {
        json = await _post({'model': model, 'messages': messages, 'max_tokens': 200, 'response_format': {'type': 'json_object'}})
            .timeout(timeout);
      } on AiServerException catch (e) {
        if (e.statusCode != 400 && e.statusCode != 422) rethrow;
        json = await _post({'model': model, 'messages': messages, 'max_tokens': 200}).timeout(timeout);
      }
      final parsed = AiService._parseJsonObject(AiService._content(json));
      if (parsed == null) return null;
      final title = parsed['title']?.toString().trim() ?? '';
      DateTime? due;
      final raw = parsed['due'];
      if (raw is String && raw.isNotEmpty && raw.toLowerCase() != 'null') due = DateTime.tryParse(raw);
      // A time in the past is a misreading, not a reminder.
      if (due != null && due.isBefore(now.subtract(const Duration(minutes: 1)))) due = null;
      if (title.isEmpty && due == null) return null;
      return (title: title, due: due);
    } catch (e) {
      debugPrint('AI reminder extraction failed: $e');
      return null;
    }
  }
}

class AiServerException implements Exception {
  final int statusCode;
  AiServerException(this.statusCode);
  @override
  String toString() => 'AI server returned HTTP $statusCode';
}
