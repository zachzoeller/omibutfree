/// What the NAS's local LLM (qwen3:8b on the golf sim PC) made of a
/// conversation. Pulled from omi-sync (GET /v1/enrichment) and kept in its own
/// table, apart from the conversation, so it never syncs back to the NAS.
import 'dart:convert';

class AiTask {
  final String title;
  final String? due; // YYYY-MM-DD
  final String details;
  const AiTask(this.title, this.due, this.details);
}

class AiMemory {
  final String content;
  final String category;
  const AiMemory(this.content, this.category);
}

class AiSummary {
  final String title;
  final String summary;
  final String category;
  final bool meaningful;
  final List<String> topics;
  final List<String> people;
  final List<AiMemory> memories;
  final List<AiTask> tasks;
  final String model;
  final String enrichedAt;

  const AiSummary({
    required this.title,
    required this.summary,
    required this.category,
    required this.meaningful,
    required this.topics,
    required this.people,
    required this.memories,
    required this.tasks,
    required this.model,
    required this.enrichedAt,
  });

  static List<String> _strings(dynamic v) => v is List ? v.whereType<String>().toList() : const [];

  /// From omi-sync's JSON (one item of GET /v1/enrichment).
  factory AiSummary.fromJson(Map<String, dynamic> j) => AiSummary(
        title: j['title'] as String? ?? '',
        summary: j['summary'] as String? ?? '',
        category: j['category'] as String? ?? 'other',
        meaningful: j['meaningful'] as bool? ?? false,
        topics: _strings(j['topics']),
        people: _strings(j['people']),
        memories: [
          for (final m in (j['memories'] as List? ?? const []).whereType<Map>())
            AiMemory(m['content'] as String? ?? '', m['category'] as String? ?? 'other'),
        ],
        tasks: [
          for (final t in (j['tasks'] as List? ?? const []).whereType<Map>())
            AiTask(t['title'] as String? ?? '', t['due'] as String?, t['details'] as String? ?? ''),
        ],
        model: j['model'] as String? ?? '',
        enrichedAt: j['enriched_at'] as String? ?? '',
      );

  static AiSummary? fromDb(Object? data) {
    if (data is! String || data.isEmpty) return null;
    try {
      return AiSummary.fromJson(jsonDecode(data) as Map<String, dynamic>);
    } catch (_) {
      return null;
    }
  }
}

/// The app names conversations "Conversation 2026-12-04 18:24" (or nothing)
/// when no AI server is set. Same rule as omi-sync's isPlaceholderTitle.
bool isPlaceholderTitle(String title) {
  final t = title.trim();
  return t.isEmpty ||
      RegExp(r'^untitled( conversation)?$', caseSensitive: false).hasMatch(t) ||
      RegExp(r'^conversation \d{4}-\d{2}-\d{2}( \d{1,2}:\d{2})?$', caseSensitive: false).hasMatch(t);
}
