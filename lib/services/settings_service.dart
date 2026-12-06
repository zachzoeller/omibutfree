/// Settings service. Plain settings live in SharedPreferences; secrets
/// (API keys, sync token) live in the iOS Keychain, readable only on this
/// device and never included in iCloud or iTunes backups.
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

class SettingsService {
  static SharedPreferences? _prefs;

  static const _secure = FlutterSecureStorage(
    iOptions: IOSOptions(
      accessibility: KeychainAccessibility.first_unlock_this_device,
      synchronizable: false,
    ),
  );

  /// Keychain-backed values, cached in memory so getters stay synchronous.
  static const _secretKeys = ['deepgram_api_key', 'ai_api_key', 'sync_token'];
  static final Map<String, String> _secrets = {};

  static const String openaiBaseUrl = 'https://api.openai.com/v1';

  static Future<void> init() async {
    _prefs = await SharedPreferences.getInstance();
    await _migrateLegacySettings();
    // Talk to Claude was removed (2026-12-05): erase its Anthropic API key.
    try {
      await _secure.delete(key: 'claude_api_key');
    } catch (e) {
      debugPrint('Keychain delete failed for claude_api_key: $e');
    }
    for (final key in _secretKeys) {
      try {
        final value = await _secure.read(key: key);
        if (value != null) _secrets[key] = value;
      } catch (e) {
        debugPrint('Keychain read failed for $key: $e');
      }
    }
  }

  /// Earlier versions kept API keys in SharedPreferences (a plain plist that
  /// iOS backs up) and always talked to OpenAI. Move keys to the Keychain and
  /// keep an existing OpenAI setup working by pointing the AI server at it.
  static Future<void> _migrateLegacySettings() async {
    final p = prefs;
    final legacyDeepgram = p.getString('deepgram_api_key');
    if (legacyDeepgram != null && await _moveToKeychain('deepgram_api_key', legacyDeepgram)) {
      await p.remove('deepgram_api_key');
    }
    final legacyOpenai = p.getString('openai_api_key');
    if (legacyOpenai != null) {
      if (legacyOpenai.isNotEmpty && (p.getString('ai_base_url') ?? '').isEmpty) {
        await p.setString('ai_base_url', openaiBaseUrl);
        await p.setString('ai_model', p.getString('openai_model') ?? 'gpt-4.1-mini');
      }
      if (await _moveToKeychain('ai_api_key', legacyOpenai)) {
        await p.remove('openai_api_key');
      }
    }
    await p.remove('openai_model');
    await p.remove('icloud_backup_enabled');
  }

  /// Only drop the plaintext copy once the Keychain write has succeeded.
  static Future<bool> _moveToKeychain(String key, String value) async {
    if (value.isEmpty) return true;
    try {
      await _secure.write(key: key, value: value);
      return true;
    } catch (e) {
      debugPrint('Keychain migration failed for $key, keeping old value: $e');
      _secrets[key] = value;
      return false;
    }
  }

  static String _secret(String key) => _secrets[key] ?? '';

  static void _setSecret(String key, String value) {
    final v = value.trim();
    _secrets[key] = v;
    final write = v.isEmpty ? _secure.delete(key: key) : _secure.write(key: key, value: v);
    write.catchError((Object e) => debugPrint('Keychain write failed for $key: $e'));
  }

  static SharedPreferences get prefs {
    if (_prefs == null) {
      throw Exception('SettingsService not initialized. Call init() first.');
    }
    return _prefs!;
  }

  // API Keys (Keychain)
  static String get deepgramApiKey => _secret('deepgram_api_key');
  static set deepgramApiKey(String value) => _setSecret('deepgram_api_key', value);

  // AI server: any OpenAI-compatible /chat/completions endpoint (Ollama,
  // LM Studio, llama.cpp, OpenAI...). Empty base URL = AI features off.
  static String get aiBaseUrl => prefs.getString('ai_base_url') ?? '';
  static set aiBaseUrl(String value) {
    var v = value.trim();
    while (v.endsWith('/')) {
      v = v.substring(0, v.length - 1);
    }
    prefs.setString('ai_base_url', v);
  }

  static String get aiModel => prefs.getString('ai_model') ?? '';
  static set aiModel(String value) => prefs.setString('ai_model', value.trim());

  /// Optional: Ollama needs no key; OpenAI and some proxies do.
  static String get aiApiKey => _secret('ai_api_key');
  static set aiApiKey(String value) => _setSecret('ai_api_key', value);

  // Speech model downloads. Empty = the sherpa-onnx GitHub releases page.
  // Set to e.g. http://nas:8080/asr-models to serve the same files yourself.
  static String get modelMirrorUrl => prefs.getString('model_mirror_url') ?? '';
  static set modelMirrorUrl(String value) {
    var v = value.trim();
    while (v.endsWith('/')) {
      v = v.substring(0, v.length - 1);
    }
    prefs.setString('model_mirror_url', v);
  }

  // NAS sync (omi-sync). Empty URL = sync off.
  static String get nasUrl => prefs.getString('nas_url') ?? '';
  static set nasUrl(String value) {
    var v = value.trim();
    while (v.endsWith('/')) {
      v = v.substring(0, v.length - 1);
    }
    prefs.setString('nas_url', v);
  }

  static String get syncToken => _secret('sync_token');
  static set syncToken(String value) => _setSecret('sync_token', value);

  static bool get syncWifiOnly => prefs.getBool('sync_wifi_only') ?? false;
  static set syncWifiOnly(bool value) => prefs.setBool('sync_wifi_only', value);

  static bool get syncConfigured => nasUrl.isNotEmpty && syncToken.isNotEmpty;

  /// Identifies this install to the NAS; its change counter is per install.
  static String get syncDeviceId {
    var id = prefs.getString('sync_device_id');
    if (id == null || id.isEmpty) {
      id = const Uuid().v4();
      prefs.setString('sync_device_id', id);
    }
    return id;
  }

  static DateTime? get lastSyncAt {
    final ms = prefs.getInt('last_sync_at');
    return ms == null ? null : DateTime.fromMillisecondsSinceEpoch(ms);
  }
  static set lastSyncAt(DateTime? value) => value == null
      ? prefs.remove('last_sync_at')
      : prefs.setInt('last_sync_at', value.millisecondsSinceEpoch);

  static String get lastSyncError => prefs.getString('last_sync_error') ?? '';
  static set lastSyncError(String value) => prefs.setString('last_sync_error', value);

  /// Re-transcribe saved pendant audio with Parakeet (better text).
  static bool get refineEnabled => prefs.getBool('refine_enabled') ?? true;
  static set refineEnabled(bool v) => prefs.setBool('refine_enabled', v);

  // Settings
  static String get language => prefs.getString('language') ?? 'en';
  static set language(String value) => prefs.setString('language', value);

  // Transcription mode: 'home' (default: the phone relays the pendant's audio
  // to omi-sync, which transcribes it on the home PC), 'sherpa' (on-device
  // streaming), 'whisper' (on-device batch), or 'cloud' (Deepgram).
  static String get transcriptionMode => prefs.getString('transcription_mode') ?? 'home';
  static set transcriptionMode(String value) => prefs.setString('transcription_mode', value);

  /// Moves an existing install to 'home' once (the user chose it on 2026-12-05);
  /// after that, whatever is picked in Settings stays.
  static void migrateToHomeTranscription() {
    if (prefs.getBool('home_mode_migrated') ?? false) return;
    prefs.setString('transcription_mode', 'home');
    prefs.setBool('home_mode_migrated', true);
  }

  /// The phone only relays audio; the NAS transcribes. Phone mic recording
  /// still uses the on-phone model (it has no Opus frames to relay).
  static bool get useHome => transcriptionMode == 'home';
  
  // Whisper model size: 'tiny' or 'base'
  static String get whisperModelSize => prefs.getString('whisper_model_size') ?? 'tiny';
  static set whisperModelSize(String value) => prefs.setString('whisper_model_size', value);
  
  static bool get useLocalTranscription => transcriptionMode == 'sherpa' || transcriptionMode == 'whisper';
  // Home mode keeps Kroko for the phone microphone, so it counts as Sherpa there.
  static bool get useSherpa => transcriptionMode == 'sherpa';
  static bool get useWhisper => transcriptionMode == 'whisper';
  static bool get useDeepgram => transcriptionMode == 'cloud';
  
  // Audio source: 'omi' (default) or 'phone_mic'
  static String get audioSource => prefs.getString('audio_source') ?? 'omi';
  static set audioSource(String value) => prefs.setString('audio_source', value);
  
  static bool get useOmiDevice => audioSource == 'omi';
  static bool get usePhoneMic => audioSource == 'phone_mic';

  
  // First name for the Home greeting ("Hi Zach,"); empty means no name line.
  static String get userName => prefs.getString('user_name') ?? '';
  static set userName(String value) => prefs.setString('user_name', value.trim());

  // Saved device for auto-connect
  static String get savedDeviceId => prefs.getString('saved_device_id') ?? '';
  static set savedDeviceId(String value) => prefs.setString('saved_device_id', value);
  
  static String get savedDeviceName => prefs.getString('saved_device_name') ?? '';
  static set savedDeviceName(String value) => prefs.setString('saved_device_name', value);
  
  static void clearSavedDevice() {
    prefs.remove('saved_device_id');
    prefs.remove('saved_device_name');
  }

  // Helper
  /// Recording only needs a working transcription engine.
  static bool get canRecord => useHome || useLocalTranscription || hasDeepgramKey;
  /// Summaries, memories, tasks, chat and Hold-to-Ask need an AI server.
  static bool get hasAiServer => aiBaseUrl.isNotEmpty && aiModel.isNotEmpty;
  static bool get hasDeepgramKey => deepgramApiKey.isNotEmpty;
  
  // Notification settings
  static bool get notifyBatteryLow => prefs.getBool('notify_battery_low') ?? true;
  static set notifyBatteryLow(bool value) => prefs.setBool('notify_battery_low', value);
  
  static bool get notifyBatteryCritical => prefs.getBool('notify_battery_critical') ?? true;
  static set notifyBatteryCritical(bool value) => prefs.setBool('notify_battery_critical', value);
  
  static bool get notifyTaskReminders => prefs.getBool('notify_task_reminders') ?? true;
  static set notifyTaskReminders(bool value) => prefs.setBool('notify_task_reminders', value);
  
  static bool get notifyProcessing => prefs.getBool('notify_processing') ?? true;
  static set notifyProcessing(bool value) => prefs.setBool('notify_processing', value);
  
  // API Usage Tracking
  static double get deepgramMinutesUsed => prefs.getDouble('deepgram_minutes_used') ?? 0.0;
  static set deepgramMinutesUsed(double value) => prefs.setDouble('deepgram_minutes_used', value);
  
  static int get openaiInputTokens => prefs.getInt('openai_input_tokens') ?? 0;
  static set openaiInputTokens(int value) => prefs.setInt('openai_input_tokens', value);
  
  static int get openaiOutputTokens => prefs.getInt('openai_output_tokens') ?? 0;
  static set openaiOutputTokens(int value) => prefs.setInt('openai_output_tokens', value);
  
  // Track usage
  static void addDeepgramUsage(double minutes) {
    deepgramMinutesUsed = deepgramMinutesUsed + minutes;
  }
  
  static void addOpenAIUsage(int inputTokens, int outputTokens) {
    openaiInputTokens = openaiInputTokens + inputTokens;
    openaiOutputTokens = openaiOutputTokens + outputTokens;
  }
  
  static void resetUsageStats() {
    deepgramMinutesUsed = 0.0;
    openaiInputTokens = 0;
    openaiOutputTokens = 0;
  }
  
  // Pricing (per 1M tokens for OpenAI, per minute for Deepgram)
  static const Map<String, Map<String, double>> openaiPricing = {
    'gpt-5-nano': {'input': 0.10, 'output': 0.40},
    'gpt-5-mini': {'input': 0.40, 'output': 1.60},
    'gpt-5': {'input': 2.00, 'output': 8.00},
    'gpt-4o-mini': {'input': 0.15, 'output': 0.60},
    'gpt-4o': {'input': 2.50, 'output': 10.00},
    'gpt-4.1': {'input': 2.00, 'output': 8.00},
    'gpt-4.1-mini': {'input': 0.40, 'output': 1.60},
    'gpt-4.1-nano': {'input': 0.10, 'output': 0.40},
    'gpt-4-turbo': {'input': 10.00, 'output': 30.00},
    'gpt-3.5-turbo': {'input': 0.50, 'output': 1.50},
  };
  
  static const double deepgramPricePerMinute = 0.0059; // Nova-2 streaming
  
  // Cost calculations
  static double get deepgramCost => deepgramMinutesUsed * deepgramPricePerMinute;
  
  /// Only OpenAI's own models cost anything; a local server is free.
  static double get openaiCost {
    final pricing = openaiPricing[aiModel];
    if (pricing == null) return 0;
    final inputCost = (openaiInputTokens / 1000000) * pricing['input']!;
    final outputCost = (openaiOutputTokens / 1000000) * pricing['output']!;
    return inputCost + outputCost;
  }
  
  static double get totalApiCost => deepgramCost + openaiCost;
}
