/// Reminder alerts: a notification at the due time, repeated until the
/// reminder is completed or snoozed, with Complete / Snooze buttons that work
/// from the lock screen even if iOS has closed the app.
///
/// iOS keeps at most 64 scheduled notifications per app, so all reminder
/// alerts are rebuilt in one place ([rescheduleAll]) after any change: every
/// upcoming reminder gets its first alert (nearest first), and the nearest
/// ones also get their repeats, within [budget].
///
/// The buttons run in a background isolate (the app may not be running), so
/// they only touch notifications and append to a small file; the app applies
/// those actions to the database when it next runs, or at once if it is
/// running (via an isolate port).
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui';

import 'package:awesome_notifications/awesome_notifications.dart';
import 'package:flutter/foundation.dart';
import '../models/conversation.dart';

class PlannedAlert {
  final String taskId;
  final int repeat; // 0 = at due time, then the repeats
  final DateTime at;
  const PlannedAlert(this.taskId, this.repeat, this.at);
  @override
  String toString() => 'PlannedAlert($taskId#$repeat @ $at)';
}

class ReminderAlerts {
  static const channelKey = 'omi_task_reminders';
  static const portName = 'omi_reminder_actions';
  static const actionsFile = 'reminder_actions.jsonl';

  /// Minutes after the due time at which the alert repeats.
  static const repeatOffsets = [0, 5, 10, 20, 30];
  static const budget = 60; // of iOS's 64, leaving room for other notifications

  /// Stable notification id per reminder and repeat (fits in 31 bits).
  static int notificationId(String taskId, int repeat) {
    var h = 0x811c9dc5;
    for (final c in taskId.codeUnits) {
      h = ((h ^ c) * 0x01000193) & 0xffffffff;
    }
    return (h & 0x3fffff) * 8 + repeat;
  }

  /// Which alerts to schedule, given every task. Pure, for testing.
  static List<PlannedAlert> plan(List<Task> tasks, DateTime now, {int budget = budget}) {
    final pending = <(Task, List<DateTime>)>[];
    for (final t in tasks) {
      if (t.isCompleted || t.dueDate == null) continue;
      final times = [
        for (final m in repeatOffsets) t.dueDate!.add(Duration(minutes: m)),
      ].where((d) => d.isAfter(now)).toList();
      if (times.isNotEmpty) pending.add((t, times));
    }
    pending.sort((a, b) => a.$2.first.compareTo(b.$2.first));

    final out = <PlannedAlert>[];
    // Everyone's next alert first...
    for (final (t, times) in pending) {
      if (out.length >= budget) break;
      out.add(PlannedAlert(t.id, repeatOffsets.length - times.length, times.first));
    }
    // ...then repeats for the nearest, while there's room.
    for (final (t, times) in pending) {
      for (var i = 1; i < times.length && out.length < budget; i++) {
        out.add(PlannedAlert(t.id, repeatOffsets.length - times.length + i, times[i]));
      }
    }
    return out;
  }

  static String _when(DateTime due) {
    final h = due.hour % 12 == 0 ? 12 : due.hour % 12;
    final m = due.minute.toString().padLeft(2, '0');
    return '$h:$m ${due.hour < 12 ? 'AM' : 'PM'}';
  }

  static NotificationContent _content(String taskId, String title, DateTime due, int repeat, String docsPath) =>
      NotificationContent(
        id: notificationId(taskId, repeat),
        channelKey: channelKey,
        title: repeat == 0 ? 'Reminder' : 'Reminder · still open',
        body: '$title · ${_when(due)}',
        category: NotificationCategory.Reminder,
        notificationLayout: NotificationLayout.Default,
        wakeUpScreen: true,
        autoDismissible: true,
        payload: {'taskId': taskId, 'title': title, 'due': due.toIso8601String(), 'docs': docsPath},
      );

  static List<NotificationActionButton> get _buttons => [
        NotificationActionButton(key: 'complete', label: 'Complete', actionType: ActionType.SilentBackgroundAction),
        NotificationActionButton(key: 'snooze10', label: 'Snooze 10 min', actionType: ActionType.SilentBackgroundAction),
        NotificationActionButton(key: 'snooze60', label: 'Snooze 1 hour', actionType: ActionType.SilentBackgroundAction),
      ];

  static Future<void> _schedule(PlannedAlert a, String title, DateTime due, String docsPath) {
    return AwesomeNotifications().createNotification(
      content: _content(a.taskId, title, due, a.repeat, docsPath),
      actionButtons: _buttons,
      schedule: NotificationCalendar.fromDate(date: a.at, allowWhileIdle: true, preciseAlarm: true),
    );
  }

  /// Replaces every scheduled reminder alert with a fresh plan.
  static Future<void> rescheduleAll(List<Task> tasks, String docsPath) async {
    try {
      await AwesomeNotifications().cancelSchedulesByChannelKey(channelKey);
      final byId = {for (final t in tasks) t.id: t};
      for (final a in plan(tasks, DateTime.now())) {
        final t = byId[a.taskId]!;
        await _schedule(a, t.title, t.dueDate!, docsPath);
      }
    } catch (e) {
      debugPrint('Rescheduling reminder alerts failed: $e');
    }
  }

  /// Notification button handler. Runs in a background isolate on iOS when
  /// the app isn't running, so it uses no database and no plugins other than
  /// the notification one.
  @pragma('vm:entry-point')
  static Future<void> onAction(ReceivedAction action) async {
    final p = action.payload ?? {};
    final taskId = p['taskId'];
    final docs = p['docs'];
    if (taskId == null || docs == null) return; // a tap on the body: just opens the app
    final key = action.buttonKeyPressed;
    if (key != 'complete' && key != 'snooze10' && key != 'snooze60') return;

    for (var r = 0; r < repeatOffsets.length; r++) {
      await AwesomeNotifications().cancel(notificationId(taskId, r));
    }
    final record = <String, dynamic>{'action': key == 'complete' ? 'complete' : 'snooze', 'taskId': taskId};
    if (key != 'complete') {
      final until = DateTime.now().add(Duration(minutes: key == 'snooze10' ? 10 : 60));
      record['until'] = until.toIso8601String();
      // Alert again at the new time even if the app doesn't run before then.
      final title = p['title'] ?? 'Reminder';
      for (var r = 0; r < repeatOffsets.length; r++) {
        await _schedule(PlannedAlert(taskId, r, until.add(Duration(minutes: repeatOffsets[r]))), title, until, docs);
      }
    }
    final line = jsonEncode(record);
    File('$docs/$actionsFile').writeAsStringSync('$line\n', mode: FileMode.append, flush: true);
    IsolateNameServer.lookupPortByName(portName)?.send(line);
  }

  /// Reads and clears actions the notification buttons recorded.
  static List<Map<String, dynamic>> takePendingActions(String docsPath) {
    final f = File('$docsPath/$actionsFile');
    if (!f.existsSync()) return [];
    final lines = f.readAsLinesSync();
    f.deleteSync();
    return [
      for (final l in lines)
        if (l.trim().isNotEmpty) jsonDecode(l) as Map<String, dynamic>,
    ];
  }

  /// In the app: hear about button presses while it is running.
  static ReceivePort listen(void Function() onAction) {
    IsolateNameServer.removePortNameMapping(portName);
    final port = ReceivePort();
    IsolateNameServer.registerPortWithName(port.sendPort, portName);
    port.listen((_) => onAction());
    return port;
  }
}
