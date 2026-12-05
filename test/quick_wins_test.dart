import 'package:flutter_test/flutter_test.dart';
import 'package:omi_local/models/conversation.dart';
import 'package:omi_local/pages/home_page.dart';
import 'package:omi_local/pages/memories_page.dart';

void main() {
  test('elapsed time reads like a clock', () {
    expect(formatElapsed(const Duration(seconds: 5)), '0:05');
    expect(formatElapsed(const Duration(minutes: 4, seconds: 12)), '4:12');
    expect(formatElapsed(const Duration(hours: 1, minutes: 2, seconds: 9)), '1:02:09');
    expect(formatElapsed(const Duration(seconds: -3)), '0:00');
  });

  test('memories filter by text (any case) and category', () {
    Memory m(String id, String content, String category) =>
        Memory(id: id, content: content, category: category, createdAt: DateTime(2026, 12, 5));
    final all = [m('1', 'Benny likes soccer', 'person'), m('2', 'Prefers dark roast', 'preference'), m('3', 'Benny is 7', 'person')];
    expect(filterMemories(all, '', null).length, 3);
    expect(filterMemories(all, 'benny', null).map((x) => x.id), ['1', '3']);
    expect(filterMemories(all, '', 'preference').map((x) => x.id), ['2']);
    expect(filterMemories(all, 'soccer', 'preference'), isEmpty);
  });
}
