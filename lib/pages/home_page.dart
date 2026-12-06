/// Home tab: greeting, the live conversation, recent conversations, and chat.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../models/conversation.dart';
import '../providers/app_provider.dart';
import '../services/ble_service.dart';
import '../services/settings_service.dart';
import '../services/sync_service.dart';
import 'chat_page.dart';
import 'conversation_detail_page.dart';
import 'settings_page.dart';
import 'conversations_page.dart';
import 'memories_page.dart';
import 'reminders_page.dart';
import 'sdcard_sync_page.dart';

const _bg = Color(0xFF0A0A0A);
const _card = Color(0xFF1C1C1E);
const _live = Color(0xFF3FA535);

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  int _currentIndex = 0;

  @override
  Widget build(BuildContext context) {
    final listening = context.select<AppProvider, bool>((p) => p.isListening);
    return Scaffold(
      body: IndexedStack(
        index: _currentIndex,
        children: [
          DeviceTab(
            onNavigateToSettings: () => setState(() => _currentIndex = 4),
            onSeeAll: () => setState(() => _currentIndex = 1),
          ),
          const ConversationsPage(),
          const MemoriesPage(),
          const RemindersPage(),
          const SettingsPage(),
        ],
      ),
      bottomNavigationBar: Container(
        decoration: BoxDecoration(
          border: Border(top: BorderSide(color: Colors.white.withOpacity(0.05))),
        ),
        child: BottomNavigationBar(
          type: BottomNavigationBarType.fixed,
          backgroundColor: _bg,
          currentIndex: _currentIndex,
          onTap: (index) => setState(() => _currentIndex = index),
          selectedItemColor: const Color(0xFF6C5CE7),
          unselectedItemColor: Colors.grey.withOpacity(0.5),
          showUnselectedLabels: true,
          selectedLabelStyle: const TextStyle(fontWeight: FontWeight.w600, fontSize: 12),
          unselectedLabelStyle: const TextStyle(fontWeight: FontWeight.w500, fontSize: 12),
          elevation: 0,
          items: [
            BottomNavigationBarItem(
              icon: _LiveBadge(show: listening, child: const Icon(Icons.home_outlined)),
              activeIcon: _LiveBadge(show: listening, child: const Icon(Icons.home)),
              label: 'Home',
            ),
            const BottomNavigationBarItem(
              icon: Icon(Icons.auto_stories_outlined),
              activeIcon: Icon(Icons.auto_stories),
              label: 'Summary',
            ),
            const BottomNavigationBarItem(
              icon: Icon(Icons.psychology_outlined),
              activeIcon: Icon(Icons.psychology),
              label: 'Memories',
            ),
            const BottomNavigationBarItem(
              icon: Icon(Icons.alarm_outlined),
              activeIcon: Icon(Icons.alarm),
              label: 'Reminders',
            ),
            const BottomNavigationBarItem(
              icon: Icon(Icons.settings_outlined),
              activeIcon: Icon(Icons.settings),
              label: 'Settings',
            ),
          ],
        ),
      ),
    );
  }
}

/// A small green dot on the Home icon while recording.
class _LiveBadge extends StatelessWidget {
  final bool show;
  final Widget child;
  const _LiveBadge({required this.show, required this.child});

  @override
  Widget build(BuildContext context) => Stack(
    clipBehavior: Clip.none,
    children: [
      child,
      if (show)
        Positioned(
          right: -3,
          top: -2,
          child: Container(
            width: 9,
            height: 9,
            decoration: BoxDecoration(
              color: _live,
              shape: BoxShape.circle,
              border: Border.all(color: _bg, width: 1.5),
            ),
          ),
        ),
    ],
  );
}

/// "Good morning" / "Good afternoon" / "Good evening".
String greetingFor(DateTime now) {
  final h = now.hour;
  if (h >= 5 && h < 12) return 'Good morning';
  if (h >= 12 && h < 17) return 'Good afternoon';
  return 'Good evening';
}

/// "ZZ" for "Zach Zoeller", "Z" for "Zach", "" for blank.
String initialsOf(String name) {
  final parts = name.trim().split(RegExp(r'\s+')).where((p) => p.isNotEmpty).toList();
  if (parts.isEmpty) return '';
  final first = parts.first[0];
  return (parts.length == 1 ? first : first + parts.last[0]).toUpperCase();
}

/// "00:16:40": the live recording timer.
String formatTimer(Duration d) {
  if (d.isNegative) d = Duration.zero;
  String two(int n) => n.toString().padLeft(2, '0');
  return '${two(d.inHours)}:${two(d.inMinutes % 60)}:${two(d.inSeconds % 60)}';
}

class DeviceTab extends StatefulWidget {
  final VoidCallback? onNavigateToSettings;
  final VoidCallback? onSeeAll;

  const DeviceTab({super.key, this.onNavigateToSettings, this.onSeeAll});

  @override
  State<DeviceTab> createState() => _DeviceTabState();
}

class _DeviceTabState extends State<DeviceTab> {
  bool _isScanning = false;
  bool _isUserConnecting = false; // Track user-initiated connection
  List<BleDevice> _devices = [];

  bool _active(AppProvider p) => p.isListening || p.isUsingPhoneMic || p.deviceState == DeviceConnectionState.connected;

  @override
  Widget build(BuildContext context) {
    return Consumer<AppProvider>(
      builder: (context, provider, child) {
        final now = DateTime.now();
        final name = SettingsService.userName;
        final recent = provider.conversations.where((c) => !isBackground(c)).take(3).toList();
        return Scaffold(
          backgroundColor: _bg,
          body: Stack(
            children: [
              ListView(
                padding: const EdgeInsets.fromLTRB(0, 0, 0, 88),
                children: [
                  Stack(
                    clipBehavior: Clip.none,
                    children: [
                      // The glow scrolls away with the header, so the top row stays see-through.
                      const Positioned(top: 0, left: 0, right: 0, child: _Glow()),
                      Padding(
                        padding: EdgeInsets.fromLTRB(14, MediaQuery.paddingOf(context).top + 52, 14, 0),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            const SizedBox(height: 14),
                            GestureDetector(
                              onTap: _editName,
                              behavior: HitTestBehavior.opaque,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  if (name.isNotEmpty)
                                    Text(
                                      'Hi ${name.split(' ').first},',
                                      style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w500, height: 1.1),
                                    ),
                                  Text(
                                    '${greetingFor(now)}!',
                                    style: const TextStyle(
                                      fontSize: 30,
                                      fontWeight: FontWeight.w700,
                                      letterSpacing: -0.6,
                                      height: 1.2,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(height: 18),
                            ..._notices(provider),
                            if (_active(provider))
                              _liveCard(provider)
                            else ...[
                              _buildOmiCard(provider),
                              const SizedBox(height: 12),
                              _buildActionCard(
                                title: 'Use iPhone Microphone',
                                subtitle: 'Record directly from your phone',
                                icon: Icons.phone_iphone,
                                color: const Color(0xFF00b894),
                                onTap: SettingsService.canRecord ? () => _startPhoneMicRecording(provider) : null,
                              ),
                            ],
                            const SizedBox(height: 26),
                            Row(
                              children: [
                                const Expanded(
                                  child: Text(
                                    'Recent conversations',
                                    style: TextStyle(fontSize: 21, fontWeight: FontWeight.w600, letterSpacing: -0.3),
                                  ),
                                ),
                                Material(
                                  color: _card,
                                  shape: const StadiumBorder(),
                                  child: InkWell(
                                    customBorder: const StadiumBorder(),
                                    onTap: widget.onSeeAll,
                                    child: const Padding(
                                      padding: EdgeInsets.symmetric(horizontal: 13, vertical: 6),
                                      child: Text('See all', style: TextStyle(fontSize: 15)),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 14),
                          ],
                        ),
                      ),
                    ],
                  ),
                  if (recent.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 24),
                      child: Text(
                        'Conversations show up here once they\'re saved.',
                        style: TextStyle(fontSize: 16, color: Colors.white.withOpacity(0.5)),
                      ),
                    ),
                  ...recent.map(
                    (c) => SummaryConversationCard(
                      conversation: c,
                      isSelectionMode: false,
                      isSelected: false,
                      onTap: () => _openConversation(c),
                      onLongPress: () {},
                      onDelete: () => provider.deleteConversation(c.id),
                    ),
                  ),
                ],
              ),
              Positioned(top: 0, left: 0, right: 0, child: SafeArea(bottom: false, child: _topBar(provider, name))),
              Positioned(left: 0, right: 0, bottom: 0, child: _askBar()),
            ],
          ),
        );
      },
    );
  }

  // ---- Top bar: offline audio, battery + record button, profile ----

  Widget _topBar(AppProvider provider, String name) {
    final initials = initialsOf(name);
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 4, 14, 0),
      child: Row(
        children: [
          _GlassButton(
            tooltip: 'Offline audio',
            onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const SdCardSyncPage())),
            child: const Icon(Icons.history, size: 21),
          ),
          const Spacer(),
          Container(
            padding: const EdgeInsets.only(left: 13, right: 3, top: 3, bottom: 3),
            decoration: BoxDecoration(color: Colors.white.withOpacity(0.14), borderRadius: BorderRadius.circular(40)),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  provider.batteryLevel != null ? '${provider.batteryLevel}%' : '—',
                  style: TextStyle(fontSize: 14, color: Colors.white.withOpacity(0.8)),
                ),
                const SizedBox(width: 8),
                _RecordButton(listening: provider.isListening, onTap: () => _toggleRecording(provider)),
              ],
            ),
          ),
          const Spacer(),
          _GlassButton(
            tooltip: 'Settings',
            onTap: widget.onNavigateToSettings,
            child: initials.isEmpty
                ? const Icon(Icons.person_outline, size: 21)
                : Text(initials, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
          ),
        ],
      ),
    );
  }

  Future<void> _toggleRecording(AppProvider provider) async {
    if (provider.isListening) {
      await provider.stopListening();
    } else if (provider.deviceState == DeviceConnectionState.connected) {
      await _startListening(provider);
    } else if (!_isScanning) {
      await _startScan();
    }
  }

  // ---- Notices: model loading, transcription not set up ----

  List<Widget> _notices(AppProvider provider) {
    final out = <Widget>[];
    if (provider.modelStatus.isNotEmpty || provider.isLoadingModel) {
      out.add(
        _notice(
          leading: const SizedBox(
            width: 16,
            height: 16,
            child: CircularProgressIndicator(strokeWidth: 2, color: Colors.orange),
          ),
          text: provider.modelStatus.isNotEmpty ? provider.modelStatus : 'Loading transcription model…',
        ),
      );
    }
    if (!SettingsService.canRecord) {
      out.add(
        _notice(
          leading: const Icon(Icons.warning_amber_rounded, color: Colors.orange),
          text: 'Transcription isn\'t set up. Add a Deepgram key or use on-phone transcription.',
          action: TextButton(onPressed: widget.onNavigateToSettings, child: const Text('Settings')),
        ),
      );
    }
    return out;
  }

  Widget _notice({required Widget leading, required String text, Widget? action}) => Container(
    margin: const EdgeInsets.only(bottom: 12),
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
    decoration: BoxDecoration(color: Colors.orange.withOpacity(0.12), borderRadius: BorderRadius.circular(18)),
    child: Row(
      children: [
        leading,
        const SizedBox(width: 12),
        Expanded(child: Text(text, style: const TextStyle(fontSize: 14, height: 1.3))),
        if (action != null) action,
      ],
    ),
  );

  // ---- The live conversation card ----

  Widget _liveCard(AppProvider provider) {
    final muted = Colors.white.withOpacity(0.55);
    final since = provider.conversationSince ?? provider.listeningSince;
    final segments = provider.liveSegments;
    final relaying = provider.isRelaying;
    final homeText = ((provider.homeLive?['latest'] as Map?)?['text'] as String? ?? '').trim();
    final preview = relaying
        ? homeText
        : segments.isEmpty
        ? ''
        : segments.skip(segments.length > 4 ? segments.length - 4 : 0).map((s) => s.text.trim()).join(' ');

    return Material(
      color: _card,
      borderRadius: BorderRadius.circular(20),
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: provider.isListening && !relaying
            ? () => Navigator.push(context, MaterialPageRoute(builder: (_) => const _LiveTranscriptPage()))
            : null,
        child: Container(
          padding: const EdgeInsets.fromLTRB(16, 13, 16, 13),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: Colors.white.withOpacity(0.06)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      provider.isListening
                          ? (since != null ? summaryClock(since) : 'Listening')
                          : provider.isUsingPhoneMic
                          ? 'iPhone microphone'
                          : 'Pendant connected',
                      style: TextStyle(fontSize: 14, color: muted),
                    ),
                  ),
                  if (provider.isListening && since != null)
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                      decoration: BoxDecoration(color: _live, borderRadius: BorderRadius.circular(20)),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.radio_button_checked, size: 13, color: Colors.white),
                          const SizedBox(width: 4),
                          _Ticking(
                            builder: (now) => Text(
                              formatTimer(now.difference(since)),
                              style: const TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                                color: Colors.white,
                                fontFeatures: [FontFeature.tabularFigures()],
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 10),
              if (provider.isListening)
                Text(
                  preview.isNotEmpty
                      ? preview
                      : relaying
                      ? 'Sending audio home… the home PC transcribes it.'
                      : provider.conversationSince == null
                      ? 'Listening for speech… a conversation saves after 2 min of silence.'
                      : 'Listening…',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 16, height: 1.3, color: Colors.white.withOpacity(0.3)),
                )
              else
                Text('Not recording', style: TextStyle(fontSize: 16, color: Colors.white.withOpacity(0.3))),
              if (relaying) _HomeRelayStatus(provider: provider),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (provider.isListening && !relaying && segments.isNotEmpty)
                    _SmallPill(label: 'Save now', onTap: provider.manualSaveConversation),
                  if (provider.isListening)
                    _SmallPill(label: 'Stop', onTap: provider.stopListening)
                  else
                    _SmallPill(
                      label: 'Start listening',
                      onTap: SettingsService.canRecord ? () => _startListening(provider) : null,
                    ),
                  if (!provider.isUsingPhoneMic && provider.deviceState == DeviceConnectionState.connected)
                    _SmallPill(label: 'Disconnect', onTap: provider.disconnectDevice),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  // ---- "Ask me anything" ----

  Widget _askBar() => Container(
    padding: const EdgeInsets.fromLTRB(16, 20, 16, 10),
    decoration: BoxDecoration(
      gradient: LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [_bg.withOpacity(0), _bg.withOpacity(0.9), _bg],
        stops: const [0, 0.45, 1],
      ),
    ),
    child: Material(
      color: const Color(0xFF3A3A3C),
      shape: StadiumBorder(side: BorderSide(color: Colors.white.withOpacity(0.08))),
      child: InkWell(
        customBorder: const StadiumBorder(),
        onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const ChatPage())),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
          child: Row(
            children: [Text('Ask me anything', style: TextStyle(fontSize: 16, color: Colors.white.withOpacity(0.5)))],
          ),
        ),
      ),
    ),
  );

  void _openConversation(Conversation c) =>
      Navigator.push(context, MaterialPageRoute(builder: (_) => ConversationDetailPage(conversation: c)));

  Future<void> _editName() async {
    final controller = TextEditingController(text: SettingsService.userName);
    final name = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Your name'),
        content: TextField(
          controller: controller,
          autofocus: true,
          textCapitalization: TextCapitalization.words,
          decoration: const InputDecoration(hintText: 'First and last name'),
          onSubmitted: (v) => Navigator.pop(context, v),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(context, controller.text), child: const Text('Save')),
        ],
      ),
    );
    if (name != null && mounted) setState(() => SettingsService.userName = name);
  }

  // ---- Not connected: pick a source ----

  Widget _buildOmiCard(AppProvider provider) {
    final theme = Theme.of(context);
    // Only show connecting state for user-initiated connections
    final isConnecting = _isUserConnecting && provider.deviceState == DeviceConnectionState.connecting;

    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: isConnecting ? null : _startScan,
        borderRadius: BorderRadius.circular(20),
        child: Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: _card,
            borderRadius: BorderRadius.circular(22),
            border: Border.all(color: Colors.white.withOpacity(0.06)),
          ),
          child: Column(
            children: [
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: isConnecting ? Colors.orange.withOpacity(0.1) : const Color(0xFF6C5CE7).withOpacity(0.1),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: isConnecting
                        ? const SizedBox(
                            width: 24,
                            height: 24,
                            child: CircularProgressIndicator(strokeWidth: 2, color: Colors.orange),
                          )
                        : const Icon(Icons.bluetooth_audio, color: Color(0xFF6C5CE7)),
                  ),
                  const SizedBox(width: 16),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          isConnecting ? 'Connecting...' : 'Use Omi Device',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.bold,
                            color: theme.colorScheme.onSurface,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          isConnecting
                              ? 'Please wait while connecting to your Omi'
                              : 'Connect via Bluetooth for hands-free recording',
                          style: TextStyle(fontSize: 12, color: theme.colorScheme.onSurface.withOpacity(0.5)),
                        ),
                      ],
                    ),
                  ),
                  if (!isConnecting)
                    Icon(Icons.arrow_forward_ios, size: 16, color: theme.colorScheme.onSurface.withOpacity(0.3)),
                ],
              ),
              // Scanning results within the card
              if (_isScanning) ...[
                const SizedBox(height: 16),
                const Divider(),
                const SizedBox(height: 8),
                const Row(
                  children: [
                    SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                    SizedBox(width: 12),
                    Text('Scanning for devices...', style: TextStyle(fontWeight: FontWeight.w500, fontSize: 13)),
                  ],
                ),
                const SizedBox(height: 12),
                ..._devices.map(
                  (device) => Container(
                    margin: const EdgeInsets.only(bottom: 8),
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.surface,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: Colors.white.withOpacity(0.1)),
                    ),
                    child: Row(
                      children: [
                        const Icon(Icons.bluetooth, size: 20, color: Color(0xFF6C5CE7)),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                device.name.isNotEmpty ? device.name : 'Unknown Device',
                                style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 14),
                              ),
                              Text(
                                device.device.remoteId.str,
                                style: TextStyle(fontSize: 11, color: theme.colorScheme.onSurface.withOpacity(0.5)),
                              ),
                            ],
                          ),
                        ),
                        ElevatedButton(
                          onPressed: () => _connectToDevice(device, provider),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFF6C5CE7),
                            foregroundColor: Colors.white,
                            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                            minimumSize: Size.zero,
                            textStyle: const TextStyle(fontSize: 13),
                          ),
                          child: const Text('Connect'),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildActionCard({
    required String title,
    required String subtitle,
    required IconData icon,
    required Color color,
    required VoidCallback? onTap,
  }) {
    final theme = Theme.of(context);
    final isEnabled = onTap != null;

    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(20),
        child: Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: _card,
            borderRadius: BorderRadius.circular(22),
            border: Border.all(color: Colors.white.withOpacity(0.06)),
          ),
          child: Row(
            children: [
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: isEnabled ? color.withOpacity(0.1) : Colors.grey.withOpacity(0.1),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(icon, color: isEnabled ? color : Colors.grey),
              ),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                        color: isEnabled ? theme.colorScheme.onSurface : Colors.grey,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(subtitle, style: TextStyle(fontSize: 12, color: theme.colorScheme.onSurface.withOpacity(0.5))),
                  ],
                ),
              ),
              Icon(Icons.arrow_forward_ios, size: 16, color: theme.colorScheme.onSurface.withOpacity(0.3)),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _startScan() async {
    setState(() {
      _isScanning = true;
      _devices = [];
    });

    final provider = context.read<AppProvider>();

    await for (final devices in provider.scanForDevices()) {
      setState(() => _devices = devices);
    }

    setState(() => _isScanning = false);
  }

  Future<void> _connectToDevice(BleDevice device, AppProvider provider) async {
    setState(() => _isUserConnecting = true);
    await provider.stopScan();
    setState(() => _isScanning = false);

    final success = await provider.connectToDevice(device);

    if (mounted) {
      setState(() => _isUserConnecting = false);
      if (!success) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Failed to connect to device')));
      }
    }
  }

  Future<void> _startListening(AppProvider provider) async {
    try {
      await provider.startListening();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.toString())));
      }
    }
  }

  Future<void> _startPhoneMicRecording(AppProvider provider) async {
    try {
      await provider.startListeningWithPhoneMic();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.toString())));
      }
    }
  }
}

/// "4:05" or "1:02:09".
String formatElapsed(Duration d) {
  if (d.isNegative) d = Duration.zero;
  final h = d.inHours, m = d.inMinutes % 60, sec = d.inSeconds % 60;
  String two(int n) => n.toString().padLeft(2, '0');
  return h > 0 ? '$h:${two(m)}:${two(sec)}' : '$m:${two(sec)}';
}

/// Rebuilds its child once a second, for the recording timers.
class _Ticking extends StatefulWidget {
  final Widget Function(DateTime now) builder;
  const _Ticking({required this.builder});

  @override
  State<_Ticking> createState() => _TickingState();
}

class _TickingState extends State<_Ticking> {
  late final Timer _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));
  }

  @override
  void dispose() {
    _timer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(DateTime.now());
}

class _Glow extends StatelessWidget {
  const _Glow();

  @override
  Widget build(BuildContext context) => SizedBox(
    height: 340,
    width: double.infinity,
    child: DecoratedBox(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.centerLeft,
          end: Alignment.centerRight,
          colors: [Color(0xFFA9781C), Color(0xFFB0703A), Color(0xFF94597A), Color(0xFF5E4A9E)],
        ),
      ),
      child: DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [_bg.withOpacity(0.15), _bg.withOpacity(0.55), _bg],
            stops: const [0, 0.55, 1],
          ),
        ),
      ),
    ),
  );
}

class _GlassButton extends StatelessWidget {
  final Widget child;
  final VoidCallback? onTap;
  final String tooltip;
  const _GlassButton({required this.child, required this.onTap, required this.tooltip});

  @override
  Widget build(BuildContext context) => Tooltip(
    message: tooltip,
    child: Material(
      color: Colors.white.withOpacity(0.14),
      shape: const CircleBorder(),
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: onTap,
        child: SizedBox(width: 44, height: 44, child: Center(child: child)),
      ),
    ),
  );
}

class _RecordButton extends StatelessWidget {
  final bool listening;
  final VoidCallback onTap;
  const _RecordButton({required this.listening, required this.onTap});

  @override
  Widget build(BuildContext context) => Tooltip(
    message: listening ? 'Stop listening' : 'Start listening',
    child: GestureDetector(
      onTap: onTap,
      child: Container(
        width: 38,
        height: 38,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: listening ? const Color(0xFF0F3B2C) : const Color(0xFF2C2C2E),
          border: Border.all(color: listening ? _live : Colors.white24, width: 2),
        ),
        child: Icon(
          listening ? Icons.radio_button_checked : Icons.mic_none,
          color: listening ? _live : Colors.white70,
          size: 19,
        ),
      ),
    ),
  );
}

class _SmallPill extends StatelessWidget {
  final String label;
  final VoidCallback? onTap;
  const _SmallPill({required this.label, required this.onTap});

  @override
  Widget build(BuildContext context) => Material(
    color: Colors.white.withOpacity(onTap == null ? 0.04 : 0.08),
    shape: const StadiumBorder(),
    child: InkWell(
      customBorder: const StadiumBorder(),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        child: Text(label, style: TextStyle(fontSize: 13, color: Colors.white.withOpacity(onTap == null ? 0.3 : 0.85))),
      ),
    ),
  );
}

/// The whole live transcript, opened from the live card.
class _LiveTranscriptPage extends StatelessWidget {
  const _LiveTranscriptPage();

  static const _speakerColors = [Colors.blue, Colors.green, Colors.orange, Colors.purple, Colors.teal];

  @override
  Widget build(BuildContext context) {
    return Consumer<AppProvider>(
      builder: (context, provider, _) {
        final segments = provider.liveSegments;
        return Scaffold(
          appBar: AppBar(
            title: const Text('Live conversation'),
            actions: [
              if (segments.isNotEmpty)
                TextButton(onPressed: provider.manualSaveConversation, child: const Text('Save now')),
            ],
          ),
          body: segments.isEmpty
              ? const Center(
                  child: Text('Waiting for speech…', style: TextStyle(color: Colors.grey, fontSize: 16)),
                )
              : ListView.builder(
                  padding: const EdgeInsets.all(14),
                  itemCount: segments.length,
                  itemBuilder: (context, i) {
                    final s = segments[i];
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                            decoration: BoxDecoration(
                              color: _speakerColors[s.speakerId % _speakerColors.length],
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text('S${s.speakerId}', style: const TextStyle(color: Colors.white, fontSize: 12)),
                          ),
                          const SizedBox(width: 10),
                          Expanded(child: Text(s.text, style: const TextStyle(fontSize: 17, height: 1.35))),
                        ],
                      ),
                    );
                  },
                ),
        );
      },
    );
  }
}


/// Under the live card in home mode: how far the home PC has got.
class _HomeRelayStatus extends StatelessWidget {
  const _HomeRelayStatus({required this.provider});
  final AppProvider provider;

  @override
  Widget build(BuildContext context) => ListenableBuilder(listenable: SyncService.instance, builder: (context, _) => _build());

  Widget _build() {
    final sync = SyncService.instance;
    final waiting = (provider.homeLive?['waiting'] as num?)?.toInt() ?? 0;
    final queued = sync.pendingStream;
    final parts = [
      'Transcribed at home',
      if (queued > 0) '$queued chunk${queued == 1 ? '' : 's'} to send',
      if (waiting > 0) '$waiting waiting for the PC',
    ];
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Row(
        children: [
          Icon(Icons.home_outlined, size: 14, color: Colors.white.withOpacity(0.4)),
          const SizedBox(width: 5),
          Expanded(
            child: Text(
              parts.join(' · '),
              style: TextStyle(fontSize: 12.5, color: Colors.white.withOpacity(0.4)),
            ),
          ),
        ],
      ),
    );
  }
}
