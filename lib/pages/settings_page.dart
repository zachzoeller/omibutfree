/// Settings page for API keys and app configuration
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:path_provider/path_provider.dart';
import '../providers/app_provider.dart';
import '../services/ble_service.dart';
import '../services/settings_service.dart';
import '../services/database_service.dart';
import '../services/ai_service.dart';
import '../services/backup_exclusion.dart';
import '../services/sync_service.dart';
import '../services/refine_service.dart';
import '../services/parakeet_service.dart';
import 'device_settings_page.dart';
import 'stats_page.dart';
import 'sdcard_sync_page.dart';

class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  final _deepgramController = TextEditingController();
  final _aiUrlController = TextEditingController();
  final _aiModelController = TextEditingController();
  final _aiKeyController = TextEditingController();
  final _claudeKeyController = TextEditingController();
  bool _obscureClaudeKey = true;
  final _modelMirrorController = TextEditingController();
  bool _obscureDeepgram = true;
  bool _obscureAiKey = true;
  bool _testingAi = false;
  String? _aiTestResult;
  List<String> _aiModels = [];
  final _nasUrlController = TextEditingController();
  final _syncTokenController = TextEditingController();
  bool _obscureSyncToken = true;
  bool _testingSync = false;
  String? _syncTestResult;

  @override
  void initState() {
    super.initState();
    _deepgramController.text = SettingsService.deepgramApiKey;
    _aiUrlController.text = SettingsService.aiBaseUrl;
    _aiModelController.text = SettingsService.aiModel;
    _aiKeyController.text = SettingsService.aiApiKey;
    _claudeKeyController.text = SettingsService.claudeApiKey;
    _modelMirrorController.text = SettingsService.modelMirrorUrl;
    _nasUrlController.text = SettingsService.nasUrl;
    _syncTokenController.text = SettingsService.syncToken;
    SyncService.instance.refreshPending();
  }

  Future<void> _testAiServer() async {
    final url = SettingsService.aiBaseUrl;
    if (url.isEmpty) {
      setState(() => _aiTestResult = 'Enter a server address first');
      return;
    }
    setState(() {
      _testingAi = true;
      _aiTestResult = null;
    });
    try {
      final models = await AiService.listModels(baseUrl: url, apiKey: SettingsService.aiApiKey);
      setState(() {
        _aiModels = models;
        _aiTestResult = models.isEmpty
            ? 'Connected, but the server lists no models'
            : 'Connected · ${models.length} model${models.length == 1 ? '' : 's'} available';
      });
    } catch (e) {
      setState(() {
        _aiModels = [];
        _aiTestResult = 'Could not reach $url/models ($e)';
      });
    } finally {
      if (mounted) setState(() => _testingAi = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    
    return Scaffold(
      appBar: AppBar(
        title: const Text('Settings'),
      ),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          // Saved Device Section
          _buildSectionHeader('Connected Device'),
          Card(
            clipBehavior: Clip.antiAlias,
            child: Consumer<AppProvider>(
              builder: (context, provider, _) {
                final savedName = SettingsService.savedDeviceName;
                final isConnected = provider.deviceState == DeviceConnectionState.connected;
                
                if (savedName.isEmpty) {
                  return ListTile(
                    contentPadding: const EdgeInsets.all(20),
                    leading: Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: theme.colorScheme.surface,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Icon(Icons.bluetooth_disabled, color: theme.colorScheme.onSurface.withOpacity(0.5)),
                    ),
                    title: const Text('No device saved'),
                    subtitle: const Text('Connect to a device to get started'),
                  );
                }
                
                return Column(
                  children: [
                    ListTile(
                      onTap: isConnected ? () {
                         Navigator.push(
                           context, 
                           MaterialPageRoute(builder: (_) => const DeviceSettingsPage())
                         );
                      } : null,
                      contentPadding: const EdgeInsets.fromLTRB(20, 20, 20, 8),
                      leading: Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: isConnected ? const Color(0xFF6C5CE7).withOpacity(0.2) : theme.colorScheme.surface,
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Icon(
                          isConnected ? Icons.bluetooth_connected : Icons.bluetooth,
                          color: isConnected ? const Color(0xFF6C5CE7) : theme.colorScheme.onSurface.withOpacity(0.5),
                        ),
                      ),
                      title: Text(savedName, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
                      subtitle: Text(isConnected ? 'Connected • Tap to Configure' : 'Saved Device', 
                        style: TextStyle(color: isConnected ? const Color(0xFF6C5CE7) : null)),
                      trailing: isConnected ? Icon(Icons.arrow_forward_ios, size: 16, color: theme.colorScheme.onSurface.withOpacity(0.5)) : null,
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
                      child: Row(
                        children: [
                          Expanded(
                            child: OutlinedButton(
                              onPressed: () async {
                                await provider.forgetDevice();
                                setState(() {});
                              },
                              style: OutlinedButton.styleFrom(
                                side: BorderSide(color: theme.colorScheme.onSurface.withOpacity(0.2)),
                                foregroundColor: theme.colorScheme.onSurface,
                                padding: const EdgeInsets.symmetric(vertical: 12),
                              ),
                              child: const Text('Forget'),
                            ),
                          ),
                          if (!isConnected) ...[
                            const SizedBox(width: 12),
                            Expanded(
                              child: ElevatedButton(
                                onPressed: () {
                                  provider.scanAndConnectToSavedDevice();
                                },
                                style: ElevatedButton.styleFrom(
                                  padding: const EdgeInsets.symmetric(vertical: 12),
                                ),
                                child: const Text('Connect'),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
          const SizedBox(height: 32),

          // Transcription Mode Section
          _buildSectionHeader('Transcription Engine'),
          Card(
            clipBehavior: Clip.antiAlias,
            child: Column(
              children: [
                _buildRadioTile(
                  title: 'Cloud (Deepgram)',
                  subtitle: 'Sends your audio to Deepgram · needs API key',
                  value: 'cloud',
                  groupValue: SettingsService.transcriptionMode,
                  icon: Icons.cloud_outlined,
                  onChanged: (value) => setState(() => SettingsService.transcriptionMode = value!),
                ),
                Divider(height: 1, color: theme.dividerColor.withOpacity(0.1)),

                _buildRadioTile(
                  title: 'On phone (Whisper)',
                  subtitle: 'Batch, higher accuracy · audio stays on phone',
                  value: 'whisper',
                  groupValue: SettingsService.transcriptionMode,
                  icon: Icons.record_voice_over_outlined,
                  onChanged: (value) => setState(() => SettingsService.transcriptionMode = value!),
                ),
                
                // Whisper model size selector
                if (SettingsService.useWhisper)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(56, 0, 16, 16),
                    child: Row(
                      children: [
                        Text('Model Size:', style: TextStyle(color: theme.colorScheme.onSurface.withOpacity(0.7))),
                        const SizedBox(width: 12),
                        Expanded(
                          child: SegmentedButton<String>(
                            segments: const [
                              ButtonSegment(value: 'tiny', label: Text('Tiny'), icon: Icon(Icons.speed, size: 16)),
                              ButtonSegment(value: 'base', label: Text('Base'), icon: Icon(Icons.high_quality, size: 16)),
                            ],
                            selected: {SettingsService.whisperModelSize},
                            onSelectionChanged: (values) => setState(() => SettingsService.whisperModelSize = values.first),
                            style: ButtonStyle(
                              visualDensity: VisualDensity.compact,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                
                Divider(height: 1, color: theme.dividerColor.withOpacity(0.1)),

                _buildRadioTile(
                  title: 'On phone (Kroko)',
                  subtitle: 'Real-time, punctuated · audio stays on phone',
                  value: 'sherpa',
                  groupValue: SettingsService.transcriptionMode,
                  icon: Icons.bolt_outlined,
                  onChanged: (value) => setState(() => SettingsService.transcriptionMode = value!),
                ),
                if (SettingsService.useLocalTranscription) ...[
                  Divider(height: 1, color: theme.dividerColor.withOpacity(0.1)),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        TextField(
                          controller: _modelMirrorController,
                          keyboardType: TextInputType.url,
                          autocorrect: false,
                          decoration: const InputDecoration(
                            labelText: 'Model download address (optional)',
                            hintText: 'http://nas.local:8090/asr-models',
                          ),
                          onChanged: (value) => SettingsService.modelMirrorUrl = value,
                        ),
                        const SizedBox(height: 8),
                        Text(
                          'Speech models download once on first use. Leave empty to use the '
                          'sherpa-onnx GitHub releases, or point at your own copy. Every '
                          'download is checked against a pinned SHA-256.',
                          style: TextStyle(color: theme.colorScheme.onSurface.withOpacity(0.5), fontSize: 12),
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 24),



          // Second pass (Parakeet)
          _buildSectionHeader('Better Transcripts'),
          Card(
            child: ListenableBuilder(
              listenable: RefineService.instance,
              builder: (context, _) {
                final r = RefineService.instance;
                return FutureBuilder<bool>(
                  future: ParakeetService.isReady(),
                  builder: (context, ready) {
                    final lines = <String>[
                      if (r.isRunning && r.status.isNotEmpty) r.status,
                      if (!r.isRunning && r.pending > 0) '${r.pending} recording(s) waiting',
                      if (ready.data == false) 'Parakeet model downloads on Wi-Fi when first needed (460 MB)',
                      if (ready.data == true) 'Parakeet model ready',
                      if (r.lastError.isNotEmpty) 'Last error: ${r.lastError}',
                    ];
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SwitchListTile(
                          title: const Text('Improve saved transcripts', style: TextStyle(fontWeight: FontWeight.w600)),
                          subtitle: Text(
                            'After a conversation ends, its audio is re-transcribed on the phone with Parakeet, '
                            'which is far more accurate than live text. Also used for offline audio and reminders.',
                            style: TextStyle(color: theme.colorScheme.onSurface.withOpacity(0.6), fontSize: 12),
                          ),
                          value: SettingsService.refineEnabled,
                          activeColor: const Color(0xFF6C5CE7),
                          onChanged: (v) {
                            setState(() => SettingsService.refineEnabled = v);
                            if (v) RefineService.instance.process();
                          },
                        ),
                        if (lines.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                            child: Text(lines.join('\n'), style: const TextStyle(fontSize: 12)),
                          ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                          child: Text(
                            'Models: Kroko (Banafo, CC-BY-SA), Parakeet TDT 0.6B v2 (NVIDIA, CC-BY-4.0), '
                            'Silero VAD (MIT), via sherpa-onnx (Apache-2.0).',
                            style: TextStyle(color: theme.colorScheme.onSurface.withOpacity(0.45), fontSize: 11),
                          ),
                        ),
                      ],
                    );
                  },
                );
              },
            ),
          ),
          const SizedBox(height: 24),

          // Deepgram API Key
          if (SettingsService.useDeepgram) ...[
            _buildSectionHeader('Deepgram API Key'),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    TextField(
                      controller: _deepgramController,
                      obscureText: _obscureDeepgram,
                      decoration: InputDecoration(
                        hintText: 'Enter API Key',
                        labelText: 'API Key',
                        suffixIcon: IconButton(
                          icon: Icon(_obscureDeepgram ? Icons.visibility_outlined : Icons.visibility_off_outlined),
                          onPressed: () => setState(() => _obscureDeepgram = !_obscureDeepgram),
                        ),
                      ),
                      onChanged: (value) {
                        SettingsService.deepgramApiKey = value;
                        setState(() {});
                      },
                    ),
                    const SizedBox(height: 8),
                    Text(
                      'Get from console.deepgram.com',
                      style: TextStyle(color: theme.colorScheme.onSurface.withOpacity(0.5), fontSize: 12),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 24),
          ],

          // AI server (OpenAI-compatible)
          _buildSectionHeader('AI Server'),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Titles, summaries, memories, tasks, chat and Hold-to-Ask. '
                    'Any OpenAI-compatible server works, e.g. Ollama: '
                    'http://<mac-tailscale-ip>:11434/v1. Leave empty to turn AI off; '
                    'transcripts are only sent to the server you enter here.',
                    style: TextStyle(color: theme.colorScheme.onSurface.withOpacity(0.6), fontSize: 12),
                  ),
                  const SizedBox(height: 16),
                  TextField(
                    controller: _aiUrlController,
                    keyboardType: TextInputType.url,
                    autocorrect: false,
                    decoration: const InputDecoration(
                      labelText: 'Server address',
                      hintText: 'http://100.x.y.z:11434/v1',
                    ),
                    onChanged: (value) {
                      SettingsService.aiBaseUrl = value;
                      setState(() => _aiTestResult = null);
                    },
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _aiModelController,
                    autocorrect: false,
                    decoration: InputDecoration(
                      labelText: 'Model',
                      hintText: 'qwen3:8b',
                      suffixIcon: _aiModels.isEmpty
                          ? null
                          : PopupMenuButton<String>(
                              icon: const Icon(Icons.arrow_drop_down),
                              tooltip: 'Pick a model',
                              itemBuilder: (_) => _aiModels
                                  .map((m) => PopupMenuItem(value: m, child: Text(m)))
                                  .toList(),
                              onSelected: (m) {
                                _aiModelController.text = m;
                                setState(() => SettingsService.aiModel = m);
                              },
                            ),
                    ),
                    onChanged: (value) => setState(() => SettingsService.aiModel = value),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _aiKeyController,
                    obscureText: _obscureAiKey,
                    autocorrect: false,
                    decoration: InputDecoration(
                      labelText: 'API key (optional)',
                      hintText: 'Not needed for Ollama',
                      suffixIcon: IconButton(
                        icon: Icon(_obscureAiKey ? Icons.visibility_outlined : Icons.visibility_off_outlined),
                        onPressed: () => setState(() => _obscureAiKey = !_obscureAiKey),
                      ),
                    ),
                    onChanged: (value) => SettingsService.aiApiKey = value,
                  ),
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      OutlinedButton.icon(
                        onPressed: _testingAi ? null : _testAiServer,
                        icon: _testingAi
                            ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                            : const Icon(Icons.wifi_tethering, size: 18),
                        label: const Text('Test connection'),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          _aiTestResult ??
                              (SettingsService.hasAiServer ? 'AI features on' : 'AI features off'),
                          style: TextStyle(color: theme.colorScheme.onSurface.withOpacity(0.6), fontSize: 12),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 32),

          // Pendant triple tap → spoken conversation with Claude
          _buildSectionHeader('Talk to Claude'),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Triple-tap the pendant to talk with Claude; replies are read aloud. '
                    'Only what you say after the taps goes to Anthropic. Tap once, triple-tap, '
                    'or stay quiet for 30 seconds to end.',
                    style: TextStyle(color: theme.colorScheme.onSurface.withOpacity(0.6), fontSize: 13),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _claudeKeyController,
                    obscureText: _obscureClaudeKey,
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: InputDecoration(
                      labelText: 'Anthropic API key',
                      hintText: 'From platform.claude.com, kept in the Keychain',
                      suffixIcon: IconButton(
                        icon: Icon(_obscureClaudeKey ? Icons.visibility_outlined : Icons.visibility_off_outlined),
                        onPressed: () => setState(() => _obscureClaudeKey = !_obscureClaudeKey),
                      ),
                    ),
                    onChanged: (value) => setState(() => SettingsService.claudeApiKey = value.trim()),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    SettingsService.claudeApiKey.isEmpty ? 'Off: no key' : 'On: triple tap to talk',
                    style: TextStyle(color: theme.colorScheme.onSurface.withOpacity(0.6), fontSize: 12),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 32),

          // NAS sync (omi-sync)
          _buildSectionHeader('NAS Sync'),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: ListenableBuilder(
                listenable: SyncService.instance,
                builder: (context, _) {
                  final sync = SyncService.instance;
                  final last = sync.lastSyncAt;
                  final status = !SettingsService.syncConfigured
                      ? 'Off · enter the NAS address and token'
                      : sync.isSyncing
                          ? 'Syncing…'
                          : '${last == null ? 'Never synced' : 'Last synced ${_ago(last)}'} · ${sync.pendingCount} pending'
                              '${sync.pendingAudio > 0 ? ' · ${sync.pendingAudio} audio' : ''}';
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Copies conversations, memories and tasks to your NAS over Tailscale. '
                        'Nothing is sent anywhere else.',
                        style: TextStyle(color: theme.colorScheme.onSurface.withOpacity(0.6), fontSize: 12),
                      ),
                      const SizedBox(height: 16),
                      TextField(
                        controller: _nasUrlController,
                        keyboardType: TextInputType.url,
                        autocorrect: false,
                        decoration: const InputDecoration(
                          labelText: 'NAS address',
                          hintText: 'http://nas.your-tailnet.ts.net:8099',
                        ),
                        onChanged: (value) {
                          SettingsService.nasUrl = value;
                          setState(() => _syncTestResult = null);
                        },
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: _syncTokenController,
                        obscureText: _obscureSyncToken,
                        autocorrect: false,
                        decoration: InputDecoration(
                          labelText: 'Sync token',
                          suffixIcon: IconButton(
                            icon: Icon(_obscureSyncToken ? Icons.visibility_outlined : Icons.visibility_off_outlined),
                            onPressed: () => setState(() => _obscureSyncToken = !_obscureSyncToken),
                          ),
                        ),
                        onChanged: (value) {
                          SettingsService.syncToken = value;
                          setState(() => _syncTestResult = null);
                        },
                      ),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Wi-Fi only'),
                        subtitle: Text('Skip syncing on cellular',
                            style: TextStyle(color: theme.colorScheme.onSurface.withOpacity(0.6), fontSize: 12)),
                        value: SettingsService.syncWifiOnly,
                        onChanged: (v) => setState(() => SettingsService.syncWifiOnly = v),
                        activeColor: const Color(0xFF6C5CE7),
                      ),
                      const SizedBox(height: 4),
                      Row(
                        children: [
                          Icon(
                            sync.lastError.isNotEmpty && SettingsService.syncConfigured
                                ? Icons.error_outline
                                : Icons.cloud_done_outlined,
                            size: 18,
                            color: sync.lastError.isNotEmpty && SettingsService.syncConfigured
                                ? Colors.orange
                                : theme.colorScheme.onSurface.withOpacity(0.6),
                          ),
                          const SizedBox(width: 8),
                          Expanded(child: Text(status, style: const TextStyle(fontSize: 13))),
                        ],
                      ),
                      if (sync.lastError.isNotEmpty && SettingsService.syncConfigured) ...[
                        const SizedBox(height: 4),
                        Text(sync.lastError, style: const TextStyle(color: Colors.orange, fontSize: 12)),
                      ],
                      if (_syncTestResult != null) ...[
                        const SizedBox(height: 4),
                        Text(_syncTestResult!,
                            style: TextStyle(color: theme.colorScheme.onSurface.withOpacity(0.7), fontSize: 12)),
                      ],
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          OutlinedButton.icon(
                            onPressed: _testingSync
                                ? null
                                : () async {
                                    setState(() => _testingSync = true);
                                    final r = await SyncService.instance.testConnection(
                                      url: SettingsService.nasUrl,
                                      token: SettingsService.syncToken,
                                    );
                                    if (mounted) {
                                      setState(() {
                                        _syncTestResult = r;
                                        _testingSync = false;
                                      });
                                    }
                                  },
                            icon: const Icon(Icons.wifi_tethering, size: 18),
                            label: const Text('Test'),
                          ),
                          const SizedBox(width: 12),
                          ElevatedButton.icon(
                            onPressed: !SettingsService.syncConfigured || sync.isSyncing
                                ? null
                                : () => SyncService.instance.syncNow(manual: true),
                            icon: const Icon(Icons.sync, size: 18),
                            label: const Text('Sync now'),
                          ),
                        ],
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
          const SizedBox(height: 32),

          // Notifications section
          _buildSectionHeader('Notifications'),
          Card(
            child: Column(
              children: [
                SwitchListTile(
                  title: const Text('Battery Low (50%)', style: TextStyle(fontWeight: FontWeight.w600)),
                  subtitle: Text('Alert when Omi reaches 50%',
                    style: TextStyle(color: theme.colorScheme.onSurface.withOpacity(0.6), fontSize: 13)),
                  value: SettingsService.notifyBatteryLow,
                  onChanged: (value) {
                    setState(() => SettingsService.notifyBatteryLow = value);
                  },
                  activeColor: const Color(0xFF6C5CE7),
                ),
                const Divider(height: 1),
                SwitchListTile(
                  title: const Text('Battery Critical (20%)', style: TextStyle(fontWeight: FontWeight.w600)),
                  subtitle: Text('Alert when Omi reaches 20%',
                    style: TextStyle(color: theme.colorScheme.onSurface.withOpacity(0.6), fontSize: 13)),
                  value: SettingsService.notifyBatteryCritical,
                  onChanged: (value) {
                    setState(() => SettingsService.notifyBatteryCritical = value);
                  },
                  activeColor: const Color(0xFF6C5CE7),
                ),
                const Divider(height: 1),
                SwitchListTile(
                  title: const Text('Task Reminders', style: TextStyle(fontWeight: FontWeight.w600)),
                  subtitle: Text('Reminders for scheduled tasks',
                    style: TextStyle(color: theme.colorScheme.onSurface.withOpacity(0.6), fontSize: 13)),
                  value: SettingsService.notifyTaskReminders,
                  onChanged: (value) {
                    setState(() => SettingsService.notifyTaskReminders = value);
                  },
                  activeColor: const Color(0xFF6C5CE7),
                ),
                const Divider(height: 1),
                SwitchListTile(
                  title: const Text('Processing Alerts', style: TextStyle(fontWeight: FontWeight.w600)),
                  subtitle: Text('Show "Processing: query" notifications',
                    style: TextStyle(color: theme.colorScheme.onSurface.withOpacity(0.6), fontSize: 13)),
                  value: SettingsService.notifyProcessing,
                  onChanged: (value) {
                    setState(() => SettingsService.notifyProcessing = value);
                  },
                  activeColor: const Color(0xFF6C5CE7),
                ),
              ],
            ),
          ),
          const SizedBox(height: 32),

          // Data section
          _buildSectionHeader('Data'),
          Card(
            child: Column(
              children: [
                ListTile(
                  leading: Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: const Color(0xFF00b894).withOpacity(0.1),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: const Icon(Icons.download, color: Color(0xFF00b894)),
                  ),
                  title: const Text('Export All Data', style: TextStyle(fontWeight: FontWeight.w600)),
                  subtitle: Text('Save conversations, memories & tasks as JSON',
                    style: TextStyle(color: theme.colorScheme.onSurface.withOpacity(0.6), fontSize: 13)),
                  trailing: Icon(Icons.arrow_forward_ios, size: 16, color: theme.colorScheme.onSurface.withOpacity(0.3)),
                  onTap: () => _exportAllData(context),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: const Color(0xFF6C5CE7).withOpacity(0.1),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: const Icon(Icons.bar_chart, color: Color(0xFF6C5CE7)),
                  ),
                  title: const Text('Statistics', style: TextStyle(fontWeight: FontWeight.w600)),
                  subtitle: Text('View your usage stats',
                    style: TextStyle(color: theme.colorScheme.onSurface.withOpacity(0.6), fontSize: 13)),
                  trailing: Icon(Icons.arrow_forward_ios, size: 16, color: theme.colorScheme.onSurface.withOpacity(0.3)),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(builder: (_) => const StatsPage()),
                  ),
                ),
                const Divider(height: 1),
                Consumer<AppProvider>(
                  builder: (context, provider, _) {
                    return ListTile(
                      leading: Container(
                        padding: const EdgeInsets.all(8),
                        decoration: BoxDecoration(
                          color: const Color(0xFFe17055).withOpacity(0.1),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: const Icon(Icons.sd_card, color: Color(0xFFe17055)),
                      ),
                      title: const Text('SD Card Sync', style: TextStyle(fontWeight: FontWeight.w600)),
                      subtitle: Text(
                        provider.hasStorageSupport 
                            ? 'Sync offline recordings from device'
                            : 'Connect Omi to access',
                        style: TextStyle(color: theme.colorScheme.onSurface.withOpacity(0.6), fontSize: 13)),
                      trailing: Icon(Icons.arrow_forward_ios, size: 16, color: theme.colorScheme.onSurface.withOpacity(0.3)),
                      enabled: provider.deviceState == DeviceConnectionState.connected,
                      onTap: provider.deviceState == DeviceConnectionState.connected 
                          ? () => Navigator.push(
                              context,
                              MaterialPageRoute(builder: (_) => const SdCardSyncPage()),
                            )
                          : null,
                    );
                  },
                ),
                const Divider(height: 1),
                ListTile(
                  leading: Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: const Color(0xFF0984e3).withOpacity(0.1),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Icon(
                      BackupExclusion.allExcluded ? Icons.cloud_off_outlined : Icons.cloud_outlined,
                      color: const Color(0xFF0984e3),
                    ),
                  ),
                  title: const Text('iCloud Backup', style: TextStyle(fontWeight: FontWeight.w600)),
                  subtitle: Text(
                    BackupExclusion.allExcluded
                        ? 'Excluded: conversations, audio and keys stay on this phone'
                        : 'Warning: some app data may be included in device backups',
                    style: TextStyle(color: theme.colorScheme.onSurface.withOpacity(0.6), fontSize: 13)),
                ),
              ],
            ),
          ),
          const SizedBox(height: 32),

          // About section
          Center(
            child: Column(
              children: [
                Text('Omi Local', style: TextStyle(color: theme.colorScheme.onSurface, fontWeight: FontWeight.bold)),
                const SizedBox(height: 4),
                Text('Version 2.1.0 • Self-Hosted', style: TextStyle(color: theme.colorScheme.onSurface.withOpacity(0.5), fontSize: 12)),
              ],
            ),
          ),
          const SizedBox(height: 32),
        ],
      ),
    );
  }

  String _ago(DateTime t) {
    final d = DateTime.now().difference(t);
    if (d.inSeconds < 60) return 'just now';
    if (d.inMinutes < 60) return '${d.inMinutes} min ago';
    if (d.inHours < 24) return '${d.inHours} h ago';
    return '${d.inDays} d ago';
  }

  Widget _buildSectionHeader(String title) {
    return Padding(
      padding: const EdgeInsets.only(left: 4, bottom: 12),
      child: Text(
        title.toUpperCase(),
        style: TextStyle(
          fontWeight: FontWeight.w700, 
          fontSize: 12,
          letterSpacing: 1.2,
          color: Theme.of(context).colorScheme.primary,
        ),
      ),
    );
  }

  Widget _buildRadioTile({
    required String title,
    required String subtitle,
    required String value,
    required String groupValue,
    required IconData icon,
    required ValueChanged<String?> onChanged,
  }) {
    final isSelected = value == groupValue;
    final theme = Theme.of(context);
    
    return RadioListTile<String>(
      title: Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
      subtitle: Text(subtitle, style: TextStyle(color: theme.colorScheme.onSurface.withOpacity(0.6), fontSize: 13)),
      value: value,
      groupValue: groupValue,
      onChanged: onChanged,
      secondary: Icon(
        icon,
        color: isSelected ? const Color(0xFF6C5CE7) : theme.colorScheme.onSurface.withOpacity(0.5),
      ),
      activeColor: const Color(0xFF6C5CE7),
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
    );
  }

  @override
  void dispose() {
    _deepgramController.dispose();
    _aiUrlController.dispose();
    _aiModelController.dispose();
    _aiKeyController.dispose();
    _claudeKeyController.dispose();
    _modelMirrorController.dispose();
    _nasUrlController.dispose();
    _syncTokenController.dispose();
    super.dispose();
  }

  Future<void> _exportAllData(BuildContext context) async {
    // Store navigator before async operations
    final navigator = Navigator.of(context);
    final scaffoldMessenger = ScaffoldMessenger.of(context);
    
    // Get the render box for share positioning (needed on iPad)
    final box = context.findRenderObject() as RenderBox?;
    final sharePosition = box != null 
        ? box.localToGlobal(Offset.zero) & box.size
        : const Rect.fromLTWH(0, 0, 100, 100);
    
    // Show loading indicator
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => const Center(
        child: Card(
          child: Padding(
            padding: EdgeInsets.all(20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                CircularProgressIndicator(),
                SizedBox(height: 16),
                Text('Preparing export...'),
              ],
            ),
          ),
        ),
      ),
    );

    try {
      // Get all data
      final data = await DatabaseService.exportAllData();
      final jsonString = const JsonEncoder.withIndent('  ').convert(data);
      
      // Save to temp file
      final tempDir = await getTemporaryDirectory();
      final timestamp = DateTime.now().toIso8601String().replaceAll(':', '-').split('.').first;
      final file = File('${tempDir.path}/omi_backup_$timestamp.json');
      await file.writeAsString(jsonString);
      
      // Close loading dialog
      navigator.pop();
      
      // Share the file with proper origin for iPad
      await Share.shareXFiles(
        [XFile(file.path)],
        subject: 'Omi Local Backup',
        sharePositionOrigin: sharePosition,
      );
    } catch (e) {
      // Close loading dialog if open
      navigator.pop();
      
      scaffoldMessenger.showSnackBar(
        SnackBar(content: Text('Export failed: $e')),
      );
    }
  }
}
