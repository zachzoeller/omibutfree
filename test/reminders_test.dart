import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:omi_local/models/conversation.dart';
import 'package:omi_local/pages/reminders_page.dart';
import 'package:omi_local/services/reminder_alerts.dart';
import 'package:omi_local/services/reminder_parser.dart';

void main() {
  final now = DateTime(2026, 12, 4, 14, 0); // Friday 2 PM
  Task task(String id, {DateTime? due, bool done = false, DateTime? created}) =>
      Task(id: id, title: 'T $id', dueDate: due, isCompleted: done, createdAt: created ?? now);

  group('alert plan', () {
    test('due time plus repeats at +5, +10, +20, +30 minutes', () {
      final plan = ReminderAlerts.plan([task('a', due: now.add(const Duration(hours: 1)))], now);
      expect(plan.map((p) => p.at.difference(now).inMinutes), [60, 65, 70, 80, 90]);
      expect(plan.map((p) => p.repeat), [0, 1, 2, 3, 4]);
    });

    test('completed, undated and fully past reminders get nothing', () {
      final plan = ReminderAlerts.plan([
        task('done', due: now.add(const Duration(hours: 1)), done: true),
        task('nodate'),
        task('old', due: now.subtract(const Duration(hours: 2))),
      ], now);
      expect(plan, isEmpty);
    });

    test('a reminder due a few minutes ago keeps its remaining repeats', () {
      final plan = ReminderAlerts.plan([task('a', due: now.subtract(const Duration(minutes: 7)))], now);
      expect(plan.map((p) => p.repeat), [2, 3, 4]); // +10, +20, +30
      expect(plan.first.at, now.add(const Duration(minutes: 3)));
    });

    test('within the iOS budget: everyone gets a first alert, nearest get repeats', () {
      final tasks = [for (var i = 0; i < 30; i++) task('t$i', due: now.add(Duration(hours: 30 - i)))];
      final plan = ReminderAlerts.plan(tasks, now, budget: 60);
      expect(plan.length, 60);
      final firsts = plan.where((p) => p.repeat == 0).map((p) => p.taskId).toSet();
      expect(firsts.length, 30, reason: 'every reminder alerts at least once');
      final withRepeats = plan.where((p) => p.repeat > 0).map((p) => p.taskId).toSet();
      expect(withRepeats, {'t29', 't28', 't27', 't26', 't25', 't24', 't23', 't22'}, reason: 'the soonest');
      // More reminders than the budget: the nearest 60 get one alert each
      final many = [for (var i = 0; i < 80; i++) task('m$i', due: now.add(Duration(minutes: 10 + i)))];
      final p2 = ReminderAlerts.plan(many, now, budget: 60);
      expect(p2.length, 60);
      expect(p2.map((p) => p.taskId).toSet(), {for (var i = 0; i < 60; i++) 'm$i'});
    });

    test('notification ids are stable and distinct per reminder and repeat', () {
      expect(ReminderAlerts.notificationId('abc', 0), ReminderAlerts.notificationId('abc', 0));
      final ids = {
        for (var i = 0; i < 500; i++)
          for (var r = 0; r < 5; r++) ReminderAlerts.notificationId('task-$i', r)
      };
      expect(ids.length, 2500);
      expect(ids.every((id) => id > 0 && id < 0x7fffffff), isTrue);
    });
  });

  test('button presses recorded while the app was closed are read once', () {
    final dir = Directory.systemTemp.createTempSync('rem');
    File('${dir.path}/${ReminderAlerts.actionsFile}').writeAsStringSync(
        '${jsonEncode({'action': 'complete', 'taskId': 'a'})}\n${jsonEncode({'action': 'snooze', 'taskId': 'b', 'until': '2026-12-04T15:00:00.000'})}\n');
    final actions = ReminderAlerts.takePendingActions(dir.path);
    expect(actions.map((a) => a['action']), ['complete', 'snooze']);
    expect(ReminderAlerts.takePendingActions(dir.path), isEmpty);
    dir.deleteSync(recursive: true);
  });

  test('sections: overdue, today, upcoming, no date, done', () {
    final g = groupReminders([
      task('late', due: now.subtract(const Duration(minutes: 1))),
      task('tonight', due: DateTime(2026, 12, 4, 20)),
      task('soon', due: DateTime(2026, 12, 4, 15)),
      task('mon', due: DateTime(2026, 12, 7, 9)),
      task('loose'),
      task('fin', due: now, done: true),
    ], now);
    expect(g[ReminderSection.overdue]!.map((t) => t.id), ['late']);
    expect(g[ReminderSection.today]!.map((t) => t.id), ['soon', 'tonight']);
    expect(g[ReminderSection.upcoming]!.map((t) => t.id), ['mon']);
    expect(g[ReminderSection.noDate]!.map((t) => t.id), ['loose']);
    expect(g[ReminderSection.done]!.map((t) => t.id), ['fin']);
  });

  test('due labels', () {
    expect(formatDue(DateTime(2026, 12, 4, 15, 0), now), 'Today 3:00 PM');
    expect(formatDue(DateTime(2026, 12, 5, 9, 5), now), 'Tomorrow 9:05 AM');
    expect(formatDue(DateTime(2026, 12, 4, 0, 30), now), 'Today 12:30 AM');
    expect(formatDue(DateTime(2026, 12, 11, 12, 0), now), 'Fri Dec 11, 12:00 PM');
    expect(formatDue(DateTime(2027, 1, 2, 9, 0), now), 'Sat Jan 2 2027, 9:00 AM');
  });
}
