/// Reminders: voice reminders from a pendant double tap, tasks the AI pulled
/// from conversations, and ones added by hand. Alerts at the due time and
/// repeats until completed or snoozed (see ReminderAlerts).
import 'package:awesome_notifications/awesome_notifications.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../models/conversation.dart';
import '../providers/app_provider.dart';
import '../services/reminder_parser.dart';

enum ReminderSection { overdue, today, upcoming, noDate, done }

/// Sorts reminders into the sections shown, each in the order shown.
Map<ReminderSection, List<Task>> groupReminders(List<Task> tasks, DateTime now) {
  final out = {for (final s in ReminderSection.values) s: <Task>[]};
  final endOfToday = DateTime(now.year, now.month, now.day).add(const Duration(days: 1));
  for (final t in tasks) {
    final due = t.dueDate;
    final section = t.isCompleted
        ? ReminderSection.done
        : due == null
            ? ReminderSection.noDate
            : due.isBefore(now)
                ? ReminderSection.overdue
                : due.isBefore(endOfToday)
                    ? ReminderSection.today
                    : ReminderSection.upcoming;
    out[section]!.add(t);
  }
  int byDue(Task a, Task b) => a.dueDate!.compareTo(b.dueDate!);
  out[ReminderSection.overdue]!.sort(byDue);
  out[ReminderSection.today]!.sort(byDue);
  out[ReminderSection.upcoming]!.sort(byDue);
  out[ReminderSection.noDate]!.sort((a, b) => b.createdAt.compareTo(a.createdAt));
  out[ReminderSection.done]!.sort((a, b) => b.createdAt.compareTo(a.createdAt));
  return out;
}

class RemindersPage extends StatefulWidget {
  const RemindersPage({super.key});
  @override
  State<RemindersPage> createState() => _RemindersPageState();
}

class _RemindersPageState extends State<RemindersPage> {
  bool _showDone = false;
  bool? _notificationsAllowed;

  @override
  void initState() {
    super.initState();
    AwesomeNotifications().isNotificationAllowed().then((v) {
      if (mounted) setState(() => _notificationsAllowed = v);
    });
  }

  static const _accent = Color(0xFF6C5CE7);

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Reminders')),
      floatingActionButton: FloatingActionButton(
        backgroundColor: _accent,
        onPressed: () => _edit(context, null),
        tooltip: 'New reminder',
        child: const Icon(Icons.add),
      ),
      body: Consumer<AppProvider>(
        builder: (context, provider, _) {
          final now = DateTime.now();
          final groups = groupReminders(provider.tasks, now);
          final open = provider.tasks.where((t) => !t.isCompleted).isNotEmpty;
          return ListView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 96),
            children: [
              if (_notificationsAllowed == false) _permissionBanner(),
              if (!open) _empty(),
              _section(context, 'Overdue', groups[ReminderSection.overdue]!, now, color: Colors.redAccent),
              _section(context, 'Today', groups[ReminderSection.today]!, now),
              _section(context, 'Upcoming', groups[ReminderSection.upcoming]!, now),
              _section(context, 'No date', groups[ReminderSection.noDate]!, now),
              if (groups[ReminderSection.done]!.isNotEmpty)
                TextButton(
                  onPressed: () => setState(() => _showDone = !_showDone),
                  child: Text(_showDone ? 'Hide completed' : 'Show completed (${groups[ReminderSection.done]!.length})'),
                ),
              if (_showDone) _section(context, 'Completed', groups[ReminderSection.done]!.take(50).toList(), now),
            ],
          );
        },
      ),
    );
  }

  Widget _permissionBanner() => Card(
        color: Colors.orange.withOpacity(0.15),
        child: ListTile(
          leading: const Icon(Icons.notifications_off_outlined, color: Colors.orange),
          title: const Text('Notifications are off'),
          subtitle: const Text('Reminders can\'t alert you until they are allowed.'),
          trailing: TextButton(
            onPressed: () async {
              await AwesomeNotifications().requestPermissionToSendNotifications();
              final v = await AwesomeNotifications().isNotificationAllowed();
              if (mounted) setState(() => _notificationsAllowed = v);
            },
            child: const Text('Allow'),
          ),
        ),
      );

  Widget _empty() => Padding(
        padding: const EdgeInsets.symmetric(vertical: 48),
        child: Column(
          children: [
            const Icon(Icons.alarm, size: 48, color: _accent),
            const SizedBox(height: 16),
            const Text('No reminders', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            Text(
              'Double-tap your Omi and say something like\n"call Sam tomorrow at 3".',
              textAlign: TextAlign.center,
              style: TextStyle(color: Theme.of(context).colorScheme.onSurface.withOpacity(0.6)),
            ),
          ],
        ),
      );

  Widget _section(BuildContext context, String title, List<Task> tasks, DateTime now, {Color? color}) {
    if (tasks.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 16, 4, 8),
          child: Text('$title · ${tasks.length}',
              style: TextStyle(fontWeight: FontWeight.bold, color: color ?? Theme.of(context).colorScheme.onSurface)),
        ),
        Card(
          clipBehavior: Clip.antiAlias,
          child: Column(children: [for (final t in tasks) _tile(context, t, now, overdue: color != null)]),
        ),
      ],
    );
  }

  Widget _tile(BuildContext context, Task t, DateTime now, {bool overdue = false}) {
    final provider = context.read<AppProvider>();
    final muted = Theme.of(context).colorScheme.onSurface.withOpacity(0.6);
    return ListTile(
      leading: Checkbox(
        value: t.isCompleted,
        activeColor: _accent,
        onChanged: (v) => provider.toggleTaskCompletion(t.id, v ?? false),
      ),
      title: Text(
        t.title,
        style: t.isCompleted ? TextStyle(decoration: TextDecoration.lineThrough, color: muted) : null,
      ),
      subtitle: t.dueDate == null
          ? null
          : Text(formatDue(t.dueDate!, now), style: TextStyle(color: overdue ? Colors.redAccent : muted, fontSize: 13)),
      onTap: () => _edit(context, t),
      trailing: t.isCompleted
          ? null
          : PopupMenuButton<String>(
              icon: const Icon(Icons.more_horiz),
              onSelected: (v) async {
                switch (v) {
                  case 'snooze10':
                    await provider.snoozeReminder(t.id, const Duration(minutes: 10));
                  case 'snooze60':
                    await provider.snoozeReminder(t.id, const Duration(hours: 1));
                  case 'tomorrow':
                    final d = DateTime.now().add(const Duration(days: 1));
                    await provider.updateReminder(t.id, title: t.title, due: DateTime(d.year, d.month, d.day, 9));
                  case 'delete':
                    await provider.deleteTask(t.id);
                }
              },
              itemBuilder: (_) => const [
                PopupMenuItem(value: 'snooze10', child: Text('Snooze 10 min')),
                PopupMenuItem(value: 'snooze60', child: Text('Snooze 1 hour')),
                PopupMenuItem(value: 'tomorrow', child: Text('Tomorrow 9:00 AM')),
                PopupMenuItem(value: 'delete', child: Text('Delete')),
              ],
            ),
    );
  }

  /// New (task == null) or edit: title, date and time.
  Future<void> _edit(BuildContext context, Task? task) async {
    final provider = context.read<AppProvider>();
    final title = TextEditingController(text: task?.title ?? '');
    DateTime? due = task?.dueDate;
    final saved = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) => Padding(
          padding: EdgeInsets.fromLTRB(20, 20, 20, MediaQuery.of(ctx).viewInsets.bottom + 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(task == null ? 'New reminder' : 'Edit reminder',
                  style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
              const SizedBox(height: 12),
              TextField(controller: title, autofocus: task == null, decoration: const InputDecoration(labelText: 'Reminder')),
              if (task?.description != null && task!.description!.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text('Heard: "${task.description}"', style: const TextStyle(fontSize: 12, fontStyle: FontStyle.italic)),
              ],
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      icon: const Icon(Icons.event, size: 18),
                      label: Text(due == null ? 'Add date & time' : formatDue(due!, DateTime.now())),
                      onPressed: () async {
                        final now = DateTime.now();
                        final d = await showDatePicker(
                          context: ctx,
                          initialDate: due ?? now,
                          firstDate: DateTime(now.year - 1),
                          lastDate: DateTime(now.year + 5),
                        );
                        if (d == null || !ctx.mounted) return;
                        final t = await showTimePicker(
                          context: ctx,
                          initialTime: TimeOfDay.fromDateTime(due ?? now.add(const Duration(hours: 1))),
                        );
                        if (t == null) return;
                        setSheet(() => due = DateTime(d.year, d.month, d.day, t.hour, t.minute));
                      },
                    ),
                  ),
                  if (due != null)
                    IconButton(
                      tooltip: 'Remove time',
                      icon: const Icon(Icons.close),
                      onPressed: () => setSheet(() => due = null),
                    ),
                ],
              ),
              const SizedBox(height: 16),
              ElevatedButton(
                onPressed: () => Navigator.pop(ctx, true), // empty titles are ignored below
                child: const Text('Save'),
              ),
            ],
          ),
        ),
      ),
    );
    if (saved != true) return;
    final text = title.text.trim();
    if (text.isEmpty) return;
    if (task == null) {
      await provider.addReminder(title: text, due: due);
    } else {
      await provider.updateReminder(task.id, title: text, due: due, clearDue: due == null);
    }
  }
}
