/// Summary tab: conversations grouped by day, a recap card per day, search,
/// filters (All / Conversations / Days) and multi-select deletion.
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../providers/app_provider.dart';
import '../models/conversation.dart';
import 'conversation_detail_page.dart';

const _card = Color(0xFF1C1C1E);
const _accent = Color(0xFF6C5CE7);

const _months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
const _weekdays = ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday'];

DateTime _dayOf(DateTime t) => DateTime(t.year, t.month, t.day);

/// "Today", "Yesterday", "Thursday" (this week) or "Mon, Nov 30".
String summaryDayLabel(DateTime day, DateTime now) {
  final d = _dayOf(day), today = _dayOf(now);
  final ago = today.difference(d).inDays;
  if (ago == 0) return 'Today';
  if (ago == 1) return 'Yesterday';
  if (ago > 1 && ago < 7) return _weekdays[d.weekday - 1];
  final short = '${_weekdays[d.weekday - 1].substring(0, 3)}, ${_months[d.month - 1]} ${d.day}';
  return d.year == today.year ? short : '$short, ${d.year}';
}

/// "Today, Dec 5" for the recap card.
String summaryCardDate(DateTime day, DateTime now) {
  final label = summaryDayLabel(day, now);
  final date = '${_months[day.month - 1]} ${day.day}';
  return label.contains(_months[day.month - 1]) ? label : '$label, $date';
}

/// "3:42 PM"
String summaryClock(DateTime t) {
  final h = t.hour % 12 == 0 ? 12 : t.hour % 12;
  return '$h:${t.minute.toString().padLeft(2, '0')} ${t.hour < 12 ? 'AM' : 'PM'}';
}

/// "2h 52m", "38m", "45s"
String summaryLength(Duration d) {
  if (d.inSeconds < 60) return '${d.inSeconds}s';
  if (d.inMinutes < 60) return '${d.inMinutes}m';
  final m = d.inMinutes % 60;
  return m == 0 ? '${d.inHours}h' : '${d.inHours}h ${m}m';
}

/// A recording the NAS's AI judged to be TV, noise or unintelligible.
bool isBackground(Conversation c) => c.ai != null && !c.ai!.meaningful;

/// One day of conversations, newest first.
class SummaryDay {
  final DateTime day;
  final List<Conversation> conversations;
  SummaryDay(this.day, this.conversations);

  List<Conversation> get real => conversations.where((c) => !isBackground(c)).toList();
  Duration get total => real.fold(Duration.zero, (sum, c) => sum + c.duration);

  /// Most-mentioned first.
  List<String> _ranked(Iterable<String> items, int max) {
    final counts = <String, int>{};
    for (final s in items) {
      final k = s.trim();
      if (k.isNotEmpty) counts[k] = (counts[k] ?? 0) + 1;
    }
    final keys = counts.keys.toList()..sort((a, b) => counts[b]!.compareTo(counts[a]!));
    return keys.take(max).toList();
  }

  List<String> get people => _ranked(real.expand((c) => c.ai?.people ?? const <String>[]), 4);
  List<String> get categories => _ranked(real.map((c) => c.ai?.category ?? '').where((c) => c != 'other'), 4);

  /// "4 conversations · 5h 44m"
  String get headline {
    final n = real.length;
    final what = n == 1 ? '1 conversation' : '$n conversations';
    return n == 0 ? 'Only background audio' : '$what · ${summaryLength(total)}';
  }
}

/// Groups conversations by local day, newest day first.
List<SummaryDay> groupByDay(List<Conversation> conversations) {
  final byDay = <DateTime, List<Conversation>>{};
  for (final c in conversations) {
    byDay.putIfAbsent(_dayOf(c.createdAt), () => []).add(c);
  }
  final days = byDay.keys.toList()..sort((a, b) => b.compareTo(a));
  return [
    for (final d in days) SummaryDay(d, byDay[d]!..sort((a, b) => b.createdAt.compareTo(a.createdAt))),
  ];
}

enum _Filter { all, conversations, days }

class ConversationsPage extends StatefulWidget {
  const ConversationsPage({super.key});

  @override
  State<ConversationsPage> createState() => _ConversationsPageState();
}

class _ConversationsPageState extends State<ConversationsPage> {
  bool _isSelectionMode = false;
  bool _isSearching = false;
  final Set<String> _selectedIds = {};
  final TextEditingController _searchController = TextEditingController();
  String _searchQuery = '';
  _Filter _filter = _Filter.all;

  void _toggleSelectionMode() {
    setState(() {
      _isSelectionMode = !_isSelectionMode;
      if (!_isSelectionMode) _selectedIds.clear();
    });
  }

  void _toggleSelection(String id) {
    setState(() {
      if (!_selectedIds.remove(id)) _selectedIds.add(id);
      if (_selectedIds.isEmpty && _isSelectionMode) _isSelectionMode = false;
    });
  }

  Future<void> _deleteSelected(BuildContext context) async {
    if (_selectedIds.isEmpty) return;
    final confirmed = await _confirmDelete(context, _selectedIds.length);
    if (confirmed != true || !context.mounted) return;
    final provider = context.read<AppProvider>();
    for (final id in _selectedIds.toList()) {
      await provider.deleteConversation(id);
    }
    setState(() {
      _selectedIds.clear();
      _isSelectionMode = false;
    });
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  List<Conversation> _filtered(List<Conversation> conversations) {
    if (_searchQuery.isEmpty) return conversations;
    final q = _searchQuery.toLowerCase();
    return conversations
        .where((c) =>
            c.displayTitle.toLowerCase().contains(q) ||
            c.displaySummary.toLowerCase().contains(q) ||
            c.transcript.toLowerCase().contains(q))
        .toList();
  }

  void _open(BuildContext context, Conversation c) {
    if (_isSelectionMode) {
      _toggleSelection(c.id);
      return;
    }
    Navigator.push(context, MaterialPageRoute(builder: (_) => ConversationDetailPage(conversation: c)));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: Consumer<AppProvider>(
          builder: (context, provider, _) {
            final days = groupByDay(_filtered(provider.conversations));
            final now = DateTime.now();
            return RefreshIndicator(
              onRefresh: provider.loadConversations,
              child: CustomScrollView(
                physics: const AlwaysScrollableScrollPhysics(),
                slivers: [
                  SliverToBoxAdapter(child: _header(context, provider)),
                  if (provider.conversations.isEmpty)
                    const SliverFillRemaining(
                      hasScrollBody: false,
                      child: _Empty(
                        icon: Icons.auto_stories_outlined,
                        text: 'No conversations yet',
                        sub: 'Start recording to see your first summary',
                      ),
                    )
                  else if (days.isEmpty)
                    SliverFillRemaining(
                      hasScrollBody: false,
                      child: _Empty(icon: Icons.search_off, text: 'No results for "$_searchQuery"'),
                    )
                  else
                    for (final day in days) ...[
                      SliverToBoxAdapter(
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(24, 20, 24, 12),
                          child: Text(
                            summaryDayLabel(day.day, now),
                            style: TextStyle(
                                fontSize: 22, fontWeight: FontWeight.w400, color: Colors.white.withOpacity(0.85)),
                          ),
                        ),
                      ),
                      if (_filter != _Filter.conversations && _searchQuery.isEmpty)
                        SliverToBoxAdapter(
                          child: _DayCard(
                            day: day,
                            now: now,
                            onTap: () => Navigator.push(
                              context,
                              MaterialPageRoute(builder: (_) => _DayPage(day: day)),
                            ),
                          ),
                        ),
                      if (_filter != _Filter.days)
                        SliverList.builder(
                          itemCount: day.conversations.length,
                          itemBuilder: (context, i) {
                            final c = day.conversations[i];
                            return SummaryConversationCard(
                              conversation: c,
                              isSelectionMode: _isSelectionMode,
                              isSelected: _selectedIds.contains(c.id),
                              onTap: () => _open(context, c),
                              onLongPress: () {
                                if (!_isSelectionMode) {
                                  _toggleSelectionMode();
                                  _toggleSelection(c.id);
                                }
                              },
                              onDelete: () => provider.deleteConversation(c.id),
                            );
                          },
                        ),
                    ],
                  const SliverToBoxAdapter(child: SizedBox(height: 24)),
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _header(BuildContext context, AppProvider provider) {
    final selecting = _isSelectionMode;
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 16, 16, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  selecting ? '${_selectedIds.length} selected' : 'Summary',
                  style: const TextStyle(fontSize: 36, fontWeight: FontWeight.w600, letterSpacing: -0.4),
                ),
              ),
              if (selecting) ...[
                _RoundButton(
                  icon: Icons.select_all,
                  tooltip: 'Select all',
                  onPressed: () => setState(() => _selectedIds.addAll(provider.conversations.map((c) => c.id))),
                ),
                _RoundButton(
                  icon: Icons.delete_outline,
                  tooltip: 'Delete selected',
                  onPressed: _selectedIds.isEmpty ? null : () => _deleteSelected(context),
                ),
                _RoundButton(icon: Icons.close, tooltip: 'Cancel', onPressed: _toggleSelectionMode),
              ] else if (provider.conversations.isNotEmpty) ...[
                _RoundButton(
                  icon: _isSearching ? Icons.close : Icons.search,
                  tooltip: _isSearching ? 'Close search' : 'Search',
                  onPressed: () => setState(() {
                    _isSearching = !_isSearching;
                    if (!_isSearching) {
                      _searchQuery = '';
                      _searchController.clear();
                    }
                  }),
                ),
                _RoundButton(icon: Icons.checklist, tooltip: 'Select', onPressed: _toggleSelectionMode),
              ],
            ],
          ),
          if (_isSearching) ...[
            const SizedBox(height: 12),
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: TextField(
                controller: _searchController,
                autofocus: true,
                decoration: InputDecoration(
                  hintText: 'Search titles, summaries and transcripts',
                  prefixIcon: const Icon(Icons.search),
                  isDense: true,
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(14)),
                ),
                onChanged: (v) => setState(() => _searchQuery = v.trim()),
              ),
            ),
          ],
          const SizedBox(height: 16),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (final (f, label) in [
                  (_Filter.all, 'All'),
                  (_Filter.conversations, 'Conversations'),
                  (_Filter.days, 'Days'),
                ])
                  Padding(
                    padding: const EdgeInsets.only(right: 10),
                    child: _Pill(label: label, selected: _filter == f, onTap: () => setState(() => _filter = f)),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

Future<bool?> _confirmDelete(BuildContext context, int n) => showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(n == 1 ? 'Delete Conversation' : 'Delete Conversations'),
        content: Text('Delete ${n == 1 ? 'this conversation' : '$n conversations'}? '
            'Memories and reminders added from ${n == 1 ? 'it' : 'them'} are deleted too, here and on the NAS.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            style: TextButton.styleFrom(foregroundColor: Colors.red),
            child: const Text('Delete'),
          ),
        ],
      ),
    );

class _RoundButton extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;
  const _RoundButton({required this.icon, required this.tooltip, required this.onPressed});

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(left: 8),
        child: IconButton.filled(
          icon: Icon(icon, size: 22),
          tooltip: tooltip,
          onPressed: onPressed,
          style: IconButton.styleFrom(
            backgroundColor: _card,
            foregroundColor: Colors.white,
            disabledBackgroundColor: _card,
            fixedSize: const Size(48, 48),
          ),
        ),
      );
}

class _Pill extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;
  const _Pill({required this.label, required this.selected, required this.onTap});

  @override
  Widget build(BuildContext context) => Material(
        color: selected ? Colors.white : Colors.transparent,
        shape: StadiumBorder(side: BorderSide(color: Colors.white.withOpacity(selected ? 1 : 0.18))),
        child: InkWell(
          customBorder: const StadiumBorder(),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 9),
            child: Text(
              label,
              style: TextStyle(fontSize: 17, fontWeight: FontWeight.w400, color: selected ? Colors.black : Colors.white),
            ),
          ),
        ),
      );
}

class _Empty extends StatelessWidget {
  final IconData icon;
  final String text;
  final String? sub;
  const _Empty({required this.icon, required this.text, this.sub});

  @override
  Widget build(BuildContext context) => Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 56, color: Colors.grey),
            const SizedBox(height: 16),
            Text(text, style: const TextStyle(color: Colors.grey, fontSize: 18)),
            if (sub != null) ...[
              const SizedBox(height: 8),
              Text(sub!, style: const TextStyle(color: Colors.grey)),
            ],
          ],
        ),
      );
}

/// The recap at the top of each day.
class _DayCard extends StatelessWidget {
  final SummaryDay day;
  final DateTime now;
  final VoidCallback onTap;
  const _DayCard({required this.day, required this.now, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final muted = Colors.white.withOpacity(0.55);
    final titles = day.real.map((c) => c.displayTitle).where((t) => t.isNotEmpty).take(3).toList();
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      child: Material(
        color: _card,
        borderRadius: BorderRadius.circular(24),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Container(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(24),
              border: Border.all(color: Colors.white.withOpacity(0.06)),
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [_accent.withOpacity(0.22), _card],
              ),
            ),
            padding: const EdgeInsets.fromLTRB(20, 18, 20, 20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(Icons.calendar_today_outlined, size: 18, color: Color(0xFFA29BFE)),
                    const SizedBox(width: 10),
                    Text(summaryCardDate(day.day, now), style: TextStyle(fontSize: 15, color: muted)),
                    const Spacer(),
                    Icon(Icons.chevron_right, color: muted),
                  ],
                ),
                const SizedBox(height: 12),
                Text(day.headline, style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w400, height: 1.3)),
                if (titles.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Text(
                    titles.join(' · '),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 15, color: Colors.white.withOpacity(0.75), height: 1.35),
                  ),
                ],
                if (day.people.isNotEmpty || day.categories.isNotEmpty) ...[
                  const SizedBox(height: 14),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final p in day.people) _Tag(icon: Icons.person_outline, label: p),
                      for (final c in day.categories) _Tag(label: c),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _Tag extends StatelessWidget {
  final IconData? icon;
  final String label;
  const _Tag({this.icon, required this.label});

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: Colors.white.withOpacity(0.08),
          borderRadius: BorderRadius.circular(20),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) ...[
              Icon(icon, size: 14, color: Colors.white70),
              const SizedBox(width: 4),
            ],
            Text(label, style: const TextStyle(fontSize: 13, color: Colors.white70)),
          ],
        ),
      );
}

class SummaryConversationCard extends StatelessWidget {
  final Conversation conversation;
  final bool isSelectionMode;
  final bool isSelected;
  final VoidCallback onTap;
  final VoidCallback onLongPress;
  final VoidCallback onDelete;

  const SummaryConversationCard({
    required this.conversation,
    required this.isSelectionMode,
    required this.isSelected,
    required this.onTap,
    required this.onLongPress,
    required this.onDelete,
  });

  @override
  Widget build(BuildContext context) {
    final c = conversation;
    final muted = Colors.white.withOpacity(0.55);
    final dim = isBackground(c);
    final title = c.displayTitle.isNotEmpty ? c.displayTitle : 'Untitled';
    final card = Opacity(
      opacity: dim ? 0.55 : 1,
      child: Material(
        color: isSelected ? _accent.withOpacity(0.25) : _card,
        borderRadius: BorderRadius.circular(22),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          onLongPress: onLongPress,
          child: Container(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(22),
              border: Border.all(color: isSelected ? _accent : Colors.white.withOpacity(0.06)),
            ),
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 18),
            child: Row(
              children: [
                if (isSelectionMode) ...[
                  Icon(isSelected ? Icons.check_circle : Icons.radio_button_unchecked,
                      color: isSelected ? _accent : muted),
                  const SizedBox(width: 14),
                ],
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Text(summaryClock(c.createdAt), style: TextStyle(fontSize: 15, color: muted)),
                          if (c.ai != null && c.ai!.category.isNotEmpty) ...[
                            Text('  ·  ', style: TextStyle(color: muted)),
                            Text(dim ? 'background' : c.ai!.category, style: TextStyle(fontSize: 15, color: muted)),
                          ],
                          const Spacer(),
                          if (c.duration.inSeconds > 0)
                            Text(summaryLength(c.duration), style: TextStyle(fontSize: 15, color: muted)),
                        ],
                      ),
                      const SizedBox(height: 10),
                      Text(
                        title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w400, height: 1.3),
                      ),
                      if (c.displaySummary.isNotEmpty && !dim) ...[
                        const SizedBox(height: 6),
                        Text(
                          c.displaySummary,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 14, color: muted, height: 1.35),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    final padded = Padding(padding: const EdgeInsets.fromLTRB(16, 0, 16, 12), child: card);
    if (isSelectionMode) return padded;
    return Dismissible(
      key: Key(c.id),
      direction: DismissDirection.endToStart,
      background: Container(
        margin: const EdgeInsets.fromLTRB(16, 0, 16, 12),
        decoration: BoxDecoration(color: Colors.red, borderRadius: BorderRadius.circular(22)),
        alignment: Alignment.centerRight,
        padding: const EdgeInsets.only(right: 24),
        child: const Icon(Icons.delete, color: Colors.white),
      ),
      confirmDismiss: (_) async => await _confirmDelete(context, 1) ?? false,
      onDismissed: (_) => onDelete(),
      child: padded,
    );
  }
}

/// Every conversation of one day with its summary, oldest first.
class _DayPage extends StatelessWidget {
  final SummaryDay day;
  const _DayPage({required this.day});

  @override
  Widget build(BuildContext context) {
    final muted = Colors.white.withOpacity(0.55);
    final list = day.conversations.reversed.toList();
    return Scaffold(
      appBar: AppBar(title: Text(summaryCardDate(day.day, DateTime.now()))),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
        children: [
          Text(day.headline, style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w600)),
          if (day.people.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text('With ${day.people.join(', ')}', style: TextStyle(color: muted, fontSize: 15)),
          ],
          const SizedBox(height: 20),
          for (final c in list)
            InkWell(
              borderRadius: BorderRadius.circular(12),
              onTap: () =>
                  Navigator.push(context, MaterialPageRoute(builder: (_) => ConversationDetailPage(conversation: c))),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: Opacity(
                  opacity: isBackground(c) ? 0.5 : 1,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('${summaryClock(c.createdAt)} · ${summaryLength(c.duration)}',
                          style: TextStyle(color: muted, fontSize: 14)),
                      const SizedBox(height: 4),
                      Text(c.displayTitle.isNotEmpty ? c.displayTitle : 'Untitled',
                          style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
                      if (c.displaySummary.isNotEmpty) ...[
                        const SizedBox(height: 4),
                        Text(c.displaySummary, style: TextStyle(color: Colors.white.withOpacity(0.8), height: 1.4)),
                      ],
                      if (c.ai != null && c.ai!.tasks.isNotEmpty) ...[
                        const SizedBox(height: 6),
                        for (final t in c.ai!.tasks)
                          Text('• ${t.title}${t.due != null ? ' (due ${t.due})' : ''}',
                              style: TextStyle(color: muted, fontSize: 14)),
                      ],
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
