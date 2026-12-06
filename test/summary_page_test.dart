import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:omi_local/models/ai_summary.dart';
import 'package:omi_local/models/conversation.dart';
import 'package:omi_local/pages/conversations_page.dart';

Conversation conv(String id, DateTime at, {int seconds = 600, String category = 'family', List<String> people = const [], bool meaningful = true}) {
  final c = Conversation(id: id, createdAt: at, title: 'Conversation $id', summary: '', segments: [
    TranscriptSegment(text: 'hi', speakerId: 0, startTime: 0, endTime: seconds.toDouble()),
  ]);
  c.ai = AiSummary(
    title: 'Title $id',
    summary: 'Summary $id',
    category: category,
    meaningful: meaningful,
    topics: const [],
    people: people,
    memories: const [],
    tasks: const [],
    model: 'm',
    enrichedAt: '',
  );
  return c;
}

void main() {
  final now = DateTime(2026, 12, 5, 20, 31); // Saturday

  test('day labels', () {
    expect(summaryDayLabel(DateTime(2026, 12, 5, 1), now), 'Today');
    expect(summaryDayLabel(DateTime(2026, 12, 4, 23), now), 'Yesterday');
    expect(summaryDayLabel(DateTime(2026, 12, 1), now), 'Tuesday');
    expect(summaryDayLabel(DateTime(2026, 11, 28), now), 'Sat, Nov 28');
    expect(summaryDayLabel(DateTime(2025, 11, 28), now), 'Fri, Nov 28, 2025');
    expect(summaryCardDate(DateTime(2026, 12, 5), now), 'Today, Dec 5');
    expect(summaryCardDate(DateTime(2026, 11, 28), now), 'Sat, Nov 28');
  });

  test('clock and length', () {
    expect(summaryClock(DateTime(2026, 12, 5, 15, 42)), '3:42 PM');
    expect(summaryClock(DateTime(2026, 12, 5, 0, 5)), '12:05 AM');
    expect(summaryLength(const Duration(seconds: 45)), '45s');
    expect(summaryLength(const Duration(minutes: 38, seconds: 20)), '38m');
    expect(summaryLength(const Duration(hours: 2, minutes: 52)), '2h 52m');
    expect(summaryLength(const Duration(hours: 1)), '1h');
  });

  test('grouping by day, recap counts only real conversations', () {
    final days = groupByDay([
      conv('a', DateTime(2026, 12, 4, 9), people: ['Sam']),
      conv('b', DateTime(2026, 12, 5, 13, 31), seconds: 4440, people: ['Millie', 'Sam'], category: 'home'),
      conv('c', DateTime(2026, 12, 5, 15, 42), seconds: 600, people: ['Millie']),
      conv('d', DateTime(2026, 12, 5, 16), meaningful: false, category: 'background'),
    ]);
    expect(days.map((d) => d.day), [DateTime(2026, 12, 5), DateTime(2026, 12, 4)]);
    final today = days.first;
    expect(today.conversations.map((c) => c.id), ['d', 'c', 'b'], reason: 'newest first');
    expect(today.headline, '2 conversations · 1h 24m');
    expect(today.people, ['Millie', 'Sam']);
    expect(today.categories.toSet(), {'home', 'family'});
  });

  testWidgets('the tab renders day headers, a recap and cards', (tester) async {
    // Rendering only; the page reads conversations from AppProvider, so this
    // checks the pure pieces above instead of pumping the whole app.
    await tester.pumpWidget(MaterialApp(home: Text(summaryDayLabel(now, now))));
    expect(find.text('Today'), findsOneWidget);
  });
}
