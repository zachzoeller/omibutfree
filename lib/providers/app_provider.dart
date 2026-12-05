/// App state provider for device, conversations, and recording
import '../services/debug_log.dart';
import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';
import '../models/conversation.dart';
import '../services/ble_service.dart';
import '../services/database_service.dart';
import '../services/deepgram_service.dart';
import '../services/ai_service.dart';
import '../services/claude_service.dart';
import '../services/offline_sync_service.dart';
import '../services/sync_service.dart';
import '../services/reminder_alerts.dart';
import '../services/reminder_parser.dart';
import '../services/refine_service.dart';
import '../services/parakeet_service.dart';
import '../services/settings_service.dart';
import '../services/sherpa_service.dart';
import '../services/whisper_service.dart';
import '../services/opus_decoder_service.dart';
import '../services/notification_service.dart';
import '../services/mic_service.dart';
import '../services/sdcard_sync_service.dart';
import 'package:audioplayers/audioplayers.dart';
import 'package:path_provider/path_provider.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'dart:io';

class AppProvider with ChangeNotifier, WidgetsBindingObserver {
  final BleService _bleService = BleService();
  final MicService _micService = MicService();
  SdCardSyncService? _sdCardSyncService;

  /// Offline audio from the pendant (clock sync, fetch, transcribe).
  final OfflineSyncService offlineSync = OfflineSyncService();

  /// Live conversation audio, kept for the Parakeet second pass.
  LiveAudioRecorder? _liveAudio;
  RefineService get refine => RefineService.instance;
  BleService get bleService => _bleService;
  String get savedDeviceKey => SettingsService.savedDeviceId;

  // App lifecycle state
  AppLifecycleState _appLifecycleState = AppLifecycleState.resumed;
  DeepgramService? _deepgramService; // Transcription services
  SherpaService? _sherpaService;
  WhisperService? _whisperService;
  AiService? _aiService;
  OpusDecoderService? _opusDecoder;

  // Device state
  DeviceConnectionState _deviceState = DeviceConnectionState.disconnected;
  DeviceConnectionState get deviceState => _deviceState;
  int? _batteryLevel;
  int? get batteryLevel => _batteryLevel;

  // Battery notification tracking (to avoid duplicate alerts)
  bool _notified50 = false;
  bool _notified20 = false;

  bool _isListening = false;
  bool get isListening => _isListening;

  // Phone mic state
  bool _isUsingPhoneMic = false;
  bool get isUsingPhoneMic => _isUsingPhoneMic;

  // Current conversation being recorded
  Conversation? _currentConversation;
  Conversation? get currentConversation => _currentConversation;
  List<TranscriptSegment> _liveSegments = [];
  List<TranscriptSegment> get liveSegments => _liveSegments;

  // Silence detection for auto-save
  static const Duration silenceTimeout = Duration(minutes: 2);
  Timer? _silenceTimer;
  DateTime? _lastTranscriptTime;
  bool _hasActiveConversation = false;

  /// When listening started, and when the current conversation's first words
  /// came in; the Live tab shows timers from these.
  DateTime? _listeningSince;
  DateTime? get listeningSince => _listeningSince;
  DateTime? _conversationSince;
  DateTime? get conversationSince => _conversationSince;

  // Timer for connection polling
  Timer? _reconnectTimer;
  bool _isAutoReconnectEnabled = true;

  // Hold-to-Ask AI
  DateTime? _buttonPressStartTime;
  String _aiQueryTranscript = ''; // Captured text from active transcriber
  bool _isHoldToAskActive = false;
  bool _isAiQueryProcessing = false; // Pauses main conversation transcription
  bool _isProcessingButtonEvent = false; // Debounce for button events
  bool get isHoldToAskActive => _isHoldToAskActive;
  bool get isAiQueryProcessing => _isAiQueryProcessing;

  // Conversations list
  List<Conversation> _conversations = [];
  List<Conversation> get conversations => _conversations;

  // Memories list
  List<Memory> _memories = [];
  List<Memory> get memories => _memories;

  // Tasks list
  List<Task> _tasks = [];
  List<Task> get tasks => _tasks;

  // Chat
  List<ChatMessage> _chatMessages = [];
  List<ChatMessage> get chatMessages => _chatMessages;
  bool _isChatLoading = false;
  bool get isChatLoading => _isChatLoading;

  // Audio Test
  bool _isTestingAudio = false;
  bool get isTestingAudio => _isTestingAudio;

  // Model loading state
  bool _isLoadingModel = false;
  bool get isLoadingModel => _isLoadingModel;
  List<int> _testAudioBuffer = [];
  final AudioPlayer _audioPlayer = AudioPlayer(); // Added

  // SD Card Sync
  bool _hasStorageSupport = false;
  bool get hasStorageSupport => _hasStorageSupport;
  SdCardSyncService? get sdCardSyncService => _sdCardSyncService;

  // Subscriptions
  StreamSubscription? _stateSubscription;
  StreamSubscription? _audioSubscription;
  StreamSubscription? _buttonSubscription;

  AppProvider() {
    _init();
  }

  Future<void> _init() async {
    // Register app lifecycle observer
    WidgetsBinding.instance.addObserver(this);

    try {
      // Listen to device state changes
      _stateSubscription = _bleService.stateStream.listen((state) async {
        final previousState = _deviceState;
        _deviceState = state;

        dlog('ble: state $state');
        // Auto-start listening when device connects (only if not using phone mic)
        if (state == DeviceConnectionState.connected &&
            !_isListening &&
            !_isUsingPhoneMic) {
          // Check for SD card storage support on any connection
          await _checkStorageSupport();
          _startListeningIfReady();
          // Set the pendant's clock and fetch audio it recorded while away
          unawaited(offlineSync.onConnected(_bleService, deviceKey: SettingsService.savedDeviceId));
        }

        if (state == DeviceConnectionState.disconnected) {
          // Only stop listening if we were using Omi, not phone mic
          if (_isListening && !_isUsingPhoneMic) {
            stopListening();
          }

          // Notify user of disconnection if it was previously connected
          // Only show notification if app is in background
          if (previousState == DeviceConnectionState.connected &&
              _appLifecycleState != AppLifecycleState.resumed) {
            NotificationService().showNotification(
              "Omi Disconnected",
              "Your device connection was lost.",
            );
          }
        }

        notifyListeners();
      });

      // Listen to button events
      _buttonSubscription = _bleService.buttonStream.listen(_handleButtonPress);

      // Load saved conversations, memories, and tasks
      await loadConversations();
      await loadMemories();
      await loadTasks();

      // Reminder notification buttons: apply presses made while closed, and
      // hear about new ones at once while running.
      _reminderPort = ReminderAlerts.listen(() => applyReminderActions());
      await applyReminderActions();

      // Fetch speech models now, not at the first recording: otherwise the
      // first conversation or reminder has no text while the model downloads.
      unawaited(_prefetchModels());

      // Second pass (Parakeet) on saved audio
      final jobsDir = await RefineService.jobsDir();
      // Unfinished recordings from a previous run (app killed mid-conversation)
      if (jobsDir.existsSync()) {
        for (final f in jobsDir.listSync().whereType<File>()) {
          if (f.path.endsWith('.part') || f.path.endsWith('.tmp')) f.deleteSync();
        }
      }
      _liveAudio = LiveAudioRecorder(jobsDir.path);
      // Relaunched by iOS in the background (Bluetooth state restoration):
      // leave the heavy passes for when the app is opened.
      final launchState = WidgetsBinding.instance.lifecycleState;
      if (launchState == AppLifecycleState.paused || launchState == AppLifecycleState.hidden) {
        dlog('app: started in the background ($launchState)');
        RefineService.instance.paused = true;
        offlineSync.paused = true;
      }
      refine.configure(
        load: DatabaseService.getConversation,
        save: (c) => _summarizeAndSave(c, extractItems: false),
      );
      unawaited(refine.process());

      // Finish any offline audio fetched earlier but not yet transcribed
      offlineSync.configure(save: _summarizeAndSave);
      unawaited(offlineSync.processPending(deviceKey: SettingsService.savedDeviceId));
    } catch (e) {
      debugPrint('AppProvider init error: $e');
    }

    // Start auto-reconnect timer
    _startReconnectTimer();
  }

  void _startReconnectTimer() {
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer.periodic(const Duration(seconds: 5), (timer) {
      if (!_isAutoReconnectEnabled) return;

      // Don't auto-reconnect when using phone mic
      if (_isUsingPhoneMic || _isListening) return;

      final savedId = SettingsService.savedDeviceId;
      if (savedId.isNotEmpty &&
          _deviceState == DeviceConnectionState.disconnected) {
        debugPrint('Auto-reconnect: Scanning for saved device...');
        scanAndConnectToSavedDevice();
      }
    });
  }

  Future<void> scanAndConnectToSavedDevice() async {
    final savedId = SettingsService.savedDeviceId;
    if (savedId.isNotEmpty) {
      debugPrint('Trying to auto-connect to saved device: $savedId');
      try {
        final success = await _bleService.connectToSavedDevice(savedId);
        if (success) {
          _batteryLevel = await _bleService.getBatteryLevel();
          _checkBatteryNotification();

          // Check for SD card storage support
          await _checkStorageSupport();

          notifyListeners();
          debugPrint('Auto-connected to saved device!');
        } else {
          debugPrint('Auto-connect failed - device may be out of range');
        }
      } catch (e) {
        debugPrint('Auto-connect error: $e');
      }
    }
  }

  // === Device Methods ===

  Stream<List<BleDevice>> scanForDevices() {
    return _bleService.scanForDevices();
  }

  Future<void> stopScan() async {
    await _bleService.stopScan();
  }

  Future<bool> connectToDevice(BleDevice device) async {
    final success = await _bleService.connect(device.device);
    if (success) {
      // Save device for auto-reconnect
      SettingsService.savedDeviceId = device.device.remoteId.str;
      SettingsService.savedDeviceName = device.name;

      _batteryLevel = await _bleService.getBatteryLevel();
      _checkBatteryNotification();

      // Check for SD card storage support
      await _checkStorageSupport();

      notifyListeners();
    }
    return success;
  }

  /// Check if the device supports SD card storage
  Future<void> _checkStorageSupport() async {
    _hasStorageSupport = await _bleService.hasStorageSupport();
    if (_hasStorageSupport) {
      _sdCardSyncService = SdCardSyncService(_bleService);
      debugPrint('SD card storage support detected');
    } else {
      _sdCardSyncService = null;
      debugPrint('No SD card storage support');
    }
    notifyListeners();
  }

  Future<void> disconnectDevice() async {
    await stopListening();
    await _bleService.disconnect();
    _batteryLevel = null;
    _notified50 = false;
    _notified20 = false;
    notifyListeners();
  }

  /// Check battery level and show notification at 50% and 20%
  void _checkBatteryNotification() {
    if (_batteryLevel == null) return;

    if (_batteryLevel! <= 20 && !_notified20) {
      _notified20 = true;
      if (SettingsService.notifyBatteryCritical) {
        NotificationService().showNotification(
          'Low Battery Warning',
          'Omi battery is at $_batteryLevel%. Please charge soon.',
        );
      }
    } else if (_batteryLevel! <= 50 && !_notified50) {
      _notified50 = true;
      if (SettingsService.notifyBatteryLow) {
        NotificationService().showNotification(
          'Battery Getting Low',
          'Omi battery is at $_batteryLevel%.',
        );
      }
    }

    // Reset flags when charged above thresholds
    if (_batteryLevel! > 50) {
      _notified50 = false;
      _notified20 = false;
    } else if (_batteryLevel! > 20) {
      _notified20 = false;
    }
  }

  Future<void> forgetDevice() async {
    await disconnectDevice();
    SettingsService.clearSavedDevice();
    notifyListeners();
  }

  // === Continuous Listening Methods ===

  Future<void> _startListeningIfReady() async {
    if (SettingsService.canRecord) {
      await startListening();
    }
  }

  /// Start continuous listening using Omi device
  Future<void>? _startingListening;

  Future<void> startListening() {
    // Connect and the UI can both ask at once: start only one session.
    if (_isListening) return Future.value();
    return _startingListening ??= _startListening().whenComplete(() => _startingListening = null);
  }

  Future<void> _startListening() async {
    dlog('live: startListening');
    if (_deviceState != DeviceConnectionState.connected) {
      throw Exception('No Omi device connected');
    }
    if (_isListening) return;

    _isUsingPhoneMic = false;

    if (SettingsService.transcriptionMode == 'sherpa') {
      await _startListeningWhileKrokoLoads();
      return;
    }
    await _startTranscriptionServices(useOpusEncoding: true);

    // Start audio stream from Omi device
    await _bleService.startAudioStream();

    // Initialize Opus decoder for Omi device (needed for local transcription and debug playback)
    _opusDecoder = OpusDecoderService();
    await _opusDecoder!.initialize();

    _audioSubscription = _bleService.audioStream.listen(_handleOmiAudioData);

    _isListening = true;
    _listeningSince = DateTime.now();
    _startNewConversation();
    notifyListeners();

    debugPrint(
      'Started continuous listening with Omi device (${SettingsService.transcriptionMode})',
    );
  }

  /// Starts the pendant's audio at once and loads Kroko meanwhile (up to a
  /// minute); Kroko catches up on what was said. Waiting for the model first
  /// meant no audio flowed, so a locked phone let iOS suspend the app before
  /// the model was ready and recording never started.
  Future<void> _startListeningWhileKrokoLoads() async {
    final sherpa = SherpaService(
      onTranscript: _onTranscriptReceived,
      onError: (error) => debugPrint('Sherpa error: $error'),
    );
    _sherpaService = sherpa;
    _isLoadingModel = true;

    _opusDecoder = OpusDecoderService();
    await _opusDecoder!.initialize();
    await _bleService.startAudioStream();
    _audioSubscription = _bleService.audioStream.listen(_handleOmiAudioData);
    _isListening = true;
    _listeningSince = DateTime.now();
    _startNewConversation();
    notifyListeners();
    dlog('live: pendant audio on, loading Kroko');

    try {
      await sherpa.initialize();
      if (_sherpaService == sherpa) {
        sherpa.startProcessing();
      } else {
        sherpa.dispose(); // listening stopped while it loaded
      }
    } catch (e) {
      dlog('live: Kroko failed to load: $e');
    } finally {
      _isLoadingModel = false;
      notifyListeners();
    }
  }

  /// Start continuous listening using iPhone microphone
  Future<void> startListeningWithPhoneMic() async {
    if (_isListening) return;

    // Check mic permission
    final hasPermission = await _micService.hasPermission();
    if (!hasPermission) {
      throw Exception(
        'Microphone permission denied. Please enable in Settings.',
      );
    }

    _isUsingPhoneMic = true;
    await _startTranscriptionServices(useOpusEncoding: false);

    // Start phone mic recording
    await _micService.startRecording();
    _audioSubscription = _micService.audioStream.listen(
      _handlePhoneMicAudioData,
    );

    _isListening = true;
    _listeningSince = DateTime.now();
    _startNewConversation();
    notifyListeners();

    debugPrint(
      'Started continuous listening with iPhone microphone (${SettingsService.transcriptionMode})',
    );
  }

  /// Initialize transcription services based on selected mode
  Future<void> _startTranscriptionServices({
    required bool useOpusEncoding,
  }) async {
    final transcriptionMode = SettingsService.transcriptionMode;

    // Validate API keys for cloud mode
    if (transcriptionMode == 'cloud' && !SettingsService.hasDeepgramKey) {
      throw Exception(
        'Please configure Deepgram API key in settings or switch to local transcription',
      );
    }

    // Start transcription service based on selected mode
    switch (transcriptionMode) {
      case 'sherpa':
        debugPrint(
          'Starting with LOCAL Sherpa-ONNX transcription (with diarization)',
        );
        _isLoadingModel = true;
        notifyListeners();

        _sherpaService = SherpaService(
          onTranscript: _onTranscriptReceived,
          onError: (error) => debugPrint('Sherpa error: $error'),
        );
        await _sherpaService!.initialize();
        _sherpaService!.startProcessing();

        _isLoadingModel = false;
        break;

      case 'whisper':
        debugPrint(
          'Starting with LOCAL Whisper transcription (${SettingsService.whisperModelSize})',
        );
        _isLoadingModel = true;
        notifyListeners();

        _whisperService = WhisperService(
          onTranscript: _onTranscriptReceived,
          onError: (error) => debugPrint('Whisper error: $error'),
          modelSize: SettingsService.whisperModelSize,
        );
        await _whisperService!.initialize();
        _whisperService!.startProcessing();

        _isLoadingModel = false;
        break;

      default: // 'cloud'
        debugPrint('Starting with CLOUD Deepgram transcription');
        _deepgramService = DeepgramService(
          apiKey: SettingsService.deepgramApiKey,
          language: SettingsService.language,
          onTranscript: _onTranscriptReceived,
          onError: (error) => debugPrint('Deepgram error: $error'),
          // Use linear16 for phone mic (raw PCM), opus for Omi
          encoding: useOpusEncoding ? 'opus' : 'linear16',
          sampleRate: 16000,
        );
        await _deepgramService!.connect();
    }
  }

  void _startNewConversation() {
    _liveAudio?.discard(); // no-op after a save (finish() already took it)
    _currentConversation = Conversation(
      id: const Uuid().v4(),
      createdAt: DateTime.now(),
    );
    _liveSegments = [];
    _hasActiveConversation = false;
    _conversationSince = null;
    _lastTranscriptTime = null;
    _cancelSilenceTimer();
    debugPrint('Started new conversation: ${_currentConversation!.id}');
  }

  void _onTranscriptReceived(List<TranscriptSegment> segments) {
    if (!_isListening) return;

    // Speech after a triple tap is for Claude, not the conversation.
    if (_isTalkActive) {
      _onTalkSpeech(segments);
      return;
    }

    // Speech after a double tap is a reminder, not part of the conversation.
    if (_isReminderCaptureActive) {
      for (final s in segments) {
        if (s.text.trim().isNotEmpty) _reminderTranscript += ' ${s.text.trim()}';
      }
      _reminderQuietTimer?.cancel();
      _reminderQuietTimer = Timer(reminderQuietAfterSpeech, _finishReminderCapture);
      notifyListeners();
      return;
    }

    // Check for silence to handle end-of-utterance
    // ...

    // Accumulate for Hold-to-Ask
    if (_isHoldToAskActive) {
      for (var segment in segments) {
        if (segment.text.isNotEmpty) {
          _aiQueryTranscript += " ${segment.text}";
        }
      }
    }

    // Add segments to current conversation
    _liveSegments.addAll(segments);
    _lastTranscriptTime = DateTime.now();
    _hasActiveConversation = true;
    _conversationSince ??= _lastTranscriptTime;

    // Reset silence timer
    _resetSilenceTimer();

    notifyListeners();
  }

  void _resetSilenceTimer() {
    _cancelSilenceTimer();

    _silenceTimer = Timer(silenceTimeout, () {
      if (_hasActiveConversation && _liveSegments.isNotEmpty) {
        debugPrint('Silence timeout reached - saving conversation');
        _saveCurrentConversation();
      }
    });
  }

  void _cancelSilenceTimer() {
    _silenceTimer?.cancel();
    _silenceTimer = null;
  }

  /// Save current conversation and start a new one
  Future<void> _saveCurrentConversation() async {
    if (_currentConversation == null || _liveSegments.isEmpty) {
      _startNewConversation();
      return;
    }

    // Copy data before resetting
    final conversationToSave = _currentConversation!;
    conversationToSave.segments = List.from(_liveSegments);
    // Its audio becomes a second-pass job (before a new conversation starts).
    final hasAudio = await (_liveAudio?.finish(conversationToSave.id) ?? Future.value(false));

    // Start new conversation immediately so listening continues
    _startNewConversation();
    notifyListeners();

    await _summarizeAndSave(conversationToSave);
    if (hasAudio) unawaited(refine.process());
  }


  /// Saves a finished conversation right away (so nothing is lost if the app
  /// is closed), then, if an AI server is set up, adds title, summary,
  /// memories and tasks and saves again. Used for live and offline audio.
  Future<void> _summarizeAndSave(Conversation c, {bool extractItems = true}) async {
    if (c.title.trim().isEmpty) {
      c.title = 'Conversation ${c.createdAt.toString().substring(0, 16)}';
    }
    await DatabaseService.saveConversation(c);
    await loadConversations();

    if (SettingsService.hasAiServer) {
      _aiService = AiService();

      try {
        final result = await _aiService!.summarizeConversation(
          c.transcript,
        );
        // AiService returns a placeholder title when the server is unreachable
        final title = result['title']?.toString().trim() ?? '';
        if (title.isNotEmpty && title != 'Untitled Conversation') c.title = title;
        c.summary = result['summary'] ?? c.summary;

        // Second-pass refinements only update title and summary: memories and
        // tasks were extracted on the first save (avoids duplicate reminders).
        final memories = extractItems ? (result['memories'] as List<String>? ?? []) : <String>[];
        for (final memoryContent in memories) {
          if (memoryContent.trim().isNotEmpty) {
            final hasSimilar = await DatabaseService.hasSimilarMemory(
              memoryContent,
            );
            if (!hasSimilar) {
              final memory = Memory(
                id: const Uuid().v4(),
                content: memoryContent.trim(),
                category: 'fact',
                createdAt: DateTime.now(),
                sourceConversationId: c.id,
              );
              await DatabaseService.saveMemory(memory);
              debugPrint('Saved memory: ${memory.content}');
            } else {
              debugPrint('Skipped duplicate memory: $memoryContent');
            }
          }
        }
        await loadMemories();

        // Save extracted tasks (with deduplication)
        final tasks = extractItems ? (result['tasks'] as List? ?? []) : [];
        for (final taskData in tasks) {
          if (taskData is Map && taskData['title'] != null) {
            final title = taskData['title'].toString().trim();
            if (title.isNotEmpty) {
              final hasSimilar = await DatabaseService.hasSimilarTask(title);
              if (!hasSimilar) {
                DateTime? dueDate;
                if (taskData['due_date'] != null) {
                  try {
                    dueDate = DateTime.parse(taskData['due_date'].toString());
                  } catch (e) {
                    debugPrint(
                      'Failed to parse due date: ${taskData['due_date']}',
                    );
                  }
                }
                final task = Task(
                  id: const Uuid().v4(),
                  title: title,
                  description: taskData['description']?.toString(),
                  dueDate: dueDate,
                  createdAt: DateTime.now(),
                  sourceConversationId: c.id,
                );
                await DatabaseService.saveTask(task); // alerts: loadTasks() reschedules

                debugPrint('Saved task: ${task.title} (due: ${task.dueDate})');
              } else {
                debugPrint('Skipped duplicate task: $title');
              }
            }
          }
        }
        await loadTasks();
      } catch (e) {
        debugPrint('Failed to summarize: $e');
        return;
      }

      // Second save, now with title and summary
      await DatabaseService.saveConversation(c);
      await loadConversations();
    }
    debugPrint('Saved conversation: ${c.title}');
  }

  String _modelStatus = '';
  /// Shown on the Live screen while speech models download.
  String get modelStatus => _modelStatus;

  Future<void> _prefetchModels() async {
    try {
      if (SettingsService.useSherpa) {
        _modelStatus = 'Downloading the live speech model (57 MB)…';
        notifyListeners();
        await SherpaService().ensureModel();
      }
      if (SettingsService.refineEnabled && !await ParakeetService.isReady()) {
        final net = await Connectivity().checkConnectivity();
        if (net.contains(ConnectivityResult.wifi) || net.contains(ConnectivityResult.ethernet)) {
          _modelStatus = 'Downloading the Parakeet model (460 MB)…';
          notifyListeners();
          await ParakeetService.ensureDownloaded();
        }
      }
    } catch (e) {
      debugPrint('Model prefetch failed: $e');
    } finally {
      _modelStatus = '';
      notifyListeners();
      // Recordings may have queued up while the models downloaded.
      unawaited(refine.process());
    }
  }

  // === Voice reminders (pendant double tap) ===

  static const reminderMaxDuration = Duration(seconds: 20);
  static const reminderWaitForSpeech = Duration(seconds: 8);
  static const reminderQuietAfterSpeech = Duration(milliseconds: 2500);

  bool _isReminderCaptureActive = false;
  bool get isReminderCaptureActive => _isReminderCaptureActive;
  String _reminderTranscript = '';
  List<Uint8List> _reminderFrames = [];
  Timer? _reminderMaxTimer;
  Timer? _reminderQuietTimer;

  Future<void> _startReminderCapture() async {
    debugPrint('Double tap: capturing a reminder');
    _traceReminder('start (listening=$_isListening)');
    // Words already being spoken belong to the conversation, not the reminder.
    await _flushTranscribers();
    _reminderTranscript = '';
    _reminderFrames = [];
    _isReminderCaptureActive = true;
    HapticFeedback.mediumImpact();
    _bleService.triggerHaptic(2); // "listening"
    if (!_isListening) {
      try {
        await startListening();
      } catch (e) {
        debugPrint('Reminder capture could not start listening: $e');
      }
    }
    _reminderMaxTimer = Timer(reminderMaxDuration, _finishReminderCapture);
    _reminderQuietTimer = Timer(reminderWaitForSpeech, _finishReminderCapture);
    notifyListeners();
  }

  void _traceReminder(String line) {
    final t = DateTime.now().toIso8601String().substring(11, 19);
    final prev = SettingsService.prefs.getString('reminder_debug') ?? '';
    final lines = '$prev\n$t $line'.trim().split('\n');
    SettingsService.prefs.setString('reminder_debug', lines.skip(lines.length > 40 ? lines.length - 40 : 0).join('\n'));
  }

  bool _finishingReminder = false;

  Future<void> _finishReminderCapture() async {
    // A tap and a timer can both end a capture; only the first counts.
    if (!_isReminderCaptureActive || _finishingReminder) return;
    _finishingReminder = true;
    _reminderMaxTimer?.cancel();
    _reminderQuietTimer?.cancel();
    try {
      await _flushTranscribers(); // the last words arrive while capture is still on
    } finally {
      _finishingReminder = false;
    }
    // Segments arriving during the flush restarted these; stop them again.
    _reminderMaxTimer?.cancel();
    _reminderQuietTimer?.cancel();
    _isReminderCaptureActive = false;
    notifyListeners();

    var spoken = _reminderTranscript.trim();
    _reminderTranscript = '';
    final frames = _reminderFrames;
    _reminderFrames = [];
    _traceReminder('finish: live="$spoken" frames=${frames.length}');
    // Parakeet hears the clip far better than the live model ("set a
    // reminder" came out as "said our minder"); a few seconds, if ready.
    if (frames.isNotEmpty && await ParakeetService.isReady()) {
      try {
        final decoder = OpusDecoderService();
        await decoder.initialize();
        final pcm = BytesBuilder(copy: false);
        for (final f in frames) {
          final p = decoder.decode(f);
          if (p != null) pcm.add(p);
        }
        decoder.dispose();
        final better = await ParakeetService.transcribeClipInBackground(pcm.takeBytes())
            .timeout(const Duration(seconds: 20));
        _traceReminder('parakeet="$better"');
        if (better.trim().isNotEmpty) spoken = better.trim();
      } catch (e) {
        _traceReminder('parakeet failed: $e');
        debugPrint('Reminder second pass failed, using live text: $e');
      }
    }
    if (spoken.isEmpty) {
      _bleService.triggerHaptic(1);
      _traceReminder('nothing heard');
      NotificationService().showNotification('Reminder', "Didn't catch a reminder. Double-tap and try again.");
      return;
    }

    final now = DateTime.now();
    final local = parseReminder(spoken, now);
    var title = local.title;
    var due = local.due;
    final ai = AiService.fromSettings();
    if (ai != null) {
      final r = await ai.extractReminder(spoken, now);
      if (r != null) {
        if (r.title.isNotEmpty) title = r.title;
        due = r.due ?? due;
      }
    }

    final task = await addReminder(title: title, due: due, spokenText: spoken);
    _traceReminder('saved: "${task.title}" due=${task.dueDate}');
    _bleService.triggerHaptic(3); // "saved"
    HapticFeedback.heavyImpact();
    NotificationService().showNotification(
      'Reminder set',
      task.dueDate == null ? '${task.title} · no time heard' : '${task.title} · ${formatDue(task.dueDate!, DateTime.now())}',
    );
  }

  /// On-device transcribers hold the sentence in progress until they detect
  /// its end; hand it over now (it arrives via _onTranscriptReceived).
  Future<void> _flushTranscribers() async {
    _whisperService?.flush();
    // Live decoding runs in a worker: wait until its last words arrive.
    await _sherpaService?.flush();
  }

  /// Manually save current conversation without waiting for silence
  Future<void> manualSaveConversation() async {
    await _flushTranscribers();
    if (_liveSegments.isNotEmpty) {
      await _saveCurrentConversation();
    }
  }

  /// Stop listening
  Future<void> stopListening() async {
    if (!_isListening) return;

    _cancelSilenceTimer();

    // Get the words still being transcribed into this conversation first
    await _flushTranscribers();

    // Save any pending conversation
    if (_hasActiveConversation && _liveSegments.isNotEmpty) {
      await _saveCurrentConversation();
    }
    _liveAudio?.discard(); // anything not saved above isn't kept

    await _audioSubscription?.cancel();
    _audioSubscription = null;

    // Stop audio source
    if (_isUsingPhoneMic) {
      await _micService.stopRecording();
    } else {
      await _bleService.stopAudioStream();
    }

    // Clean up transcription services
    await _deepgramService?.disconnect();
    _deepgramService = null;
    _sherpaService?.stopProcessing();
    _sherpaService?.dispose();
    _sherpaService = null;
    _whisperService?.stopProcessing();
    _whisperService?.dispose();
    _whisperService = null;

    _opusDecoder?.dispose();
    _opusDecoder = null;

    _isListening = false;
    _listeningSince = null;
    _conversationSince = null;
    _isUsingPhoneMic = false;
    _currentConversation = null;
    _liveSegments = [];
    notifyListeners();

    debugPrint('Stopped continuous listening');
  }

  // === Conversations Methods ===

  /// Hooked up once: NAS summaries arriving refresh the list.
  bool _summariesHooked = false;

  Future<void> loadConversations() async {
    if (!_summariesHooked) {
      _summariesHooked = true;
      SyncService.instance.onSummaries = () => loadConversations();
    }
    _conversations = await DatabaseService.getConversations();
    notifyListeners();
  }

  Future<void> deleteConversation(String id) async {
    await DatabaseService.deleteConversation(id);
    // Audio still waiting on the phone: improve-transcript jobs and NAS uploads.
    for (final dir in [await RefineService.jobsDir(), await OfflineSyncService.audioUploadDir()]) {
      if (!dir.existsSync()) continue;
      for (final f in dir.listSync().whereType<File>()) {
        if (f.uri.pathSegments.last.startsWith('${id}__')) {
          try {
            f.deleteSync();
          } catch (_) {}
        }
      }
    }
    await loadConversations();
    await loadMemories();
    await loadTasks();
  }

  // === Chat Methods ===

  Future<void> sendChatMessage(String message) async {
    if (message.trim().isEmpty) return;
    if (!SettingsService.hasAiServer) {
      throw Exception('Set up an AI server in Settings to use chat');
    }

    // Add user message
    _chatMessages.add(
      ChatMessage(
        id: const Uuid().v4(),
        text: message,
        isUser: true,
        createdAt: DateTime.now(),
      ),
    );
    _isChatLoading = true;
    notifyListeners();

    // Build context from recent conversations
    final context = _buildMemoryContext();

    // Get AI response
    _aiService = AiService();

    try {
      final response = await _aiService!.chat(
        userMessage: message,
        conversationContext: context,
      );

      _chatMessages.add(
        ChatMessage(
          id: const Uuid().v4(),
          text: response,
          isUser: false,
          createdAt: DateTime.now(),
        ),
      );
    } catch (e) {
      _chatMessages.add(
        ChatMessage(
          id: const Uuid().v4(),
          text: 'Error: ${e.toString()}',
          isUser: false,
          createdAt: DateTime.now(),
        ),
      );
    }

    _isChatLoading = false;
    notifyListeners();
  }

  String _buildMemoryContext() {
    final buffer = StringBuffer();

    // Include stored memories first
    if (_memories.isNotEmpty) {
      buffer.writeln('Important facts about the user:');
      for (final memory in _memories.take(20)) {
        buffer.writeln('• ${memory.content}');
      }
      buffer.writeln('');
    }

    // Then add recent conversation summaries
    if (_conversations.isNotEmpty) {
      buffer.writeln('Recent conversation summaries:');
      final recent = _conversations.take(5);
      for (final conv in recent) {
        buffer.writeln('---');
        buffer.writeln('Date: ${conv.createdAt.toString().substring(0, 16)}');
        if (conv.title.isNotEmpty) buffer.writeln('Topic: ${conv.title}');
        if (conv.summary.isNotEmpty) buffer.writeln('Summary: ${conv.summary}');
      }
    }

    return buffer.toString();
  }

  Future<void> loadMemories() async {
    _memories = await DatabaseService.getMemories();
    notifyListeners();
  }

  Future<void> deleteMemory(String id) async {
    await DatabaseService.deleteMemory(id);
    await loadMemories();
  }

  Future<void> updateMemory(String id, String content) async {
    await DatabaseService.updateMemory(id, content);
    await loadMemories();
  }

  Future<void> addMemory(String content, {String? sourceConversationId}) async {
    final memory = Memory(
      id: const Uuid().v4(),
      content: content.trim(),
      category: 'manual',
      createdAt: DateTime.now(),
      sourceConversationId: sourceConversationId,
    );
    await DatabaseService.saveMemory(memory);
    await loadMemories();
  }

  Future<void> loadTasks() async {
    _tasks = await DatabaseService.getTasks(limit: 1000);
    notifyListeners();
    // Every change to reminders goes through here: rebuild their alerts.
    final docs = await _documentsPath();
    await ReminderAlerts.rescheduleAll(_tasks, docs);
  }

  String? _docsPath;
  Future<String> _documentsPath() async => _docsPath ??= (await getApplicationDocumentsDirectory()).path;

  ReceivePort? _reminderPort;

  /// Applies Complete / Snooze presses made on reminder notifications
  /// (recorded by the background handler, possibly while the app was closed).
  Future<void> applyReminderActions() async {
    final actions = ReminderAlerts.takePendingActions(await _documentsPath());
    if (actions.isEmpty) return;
    for (final a in actions) {
      final id = a['taskId'] as String;
      if (a['action'] == 'complete') {
        await DatabaseService.updateTaskCompletion(id, true);
      } else if (a['action'] == 'snooze' && a['until'] != null) {
        await DatabaseService.updateTaskDue(id, DateTime.parse(a['until'] as String));
      }
    }
    await loadTasks();
  }

  /// Creates a reminder (from the pendant double tap, or by hand).
  Future<Task> addReminder({required String title, DateTime? due, String? spokenText}) async {
    final task = Task(
      id: const Uuid().v4(),
      title: title,
      description: spokenText,
      dueDate: due,
      createdAt: DateTime.now(),
    );
    await DatabaseService.saveTask(task);
    await loadTasks();
    return task;
  }

  Future<void> updateReminder(String id, {required String title, DateTime? due, bool clearDue = false}) async {
    await DatabaseService.updateTaskFields(id, title: title, due: due, clearDue: clearDue);
    await loadTasks();
  }

  Future<void> snoozeReminder(String id, Duration by) async {
    await DatabaseService.updateTaskDue(id, DateTime.now().add(by));
    await loadTasks();
  }

  Future<void> deleteTask(String id) async {
    await DatabaseService.deleteTask(id);
    await loadTasks();
  }

  Future<void> toggleTaskCompletion(String id, bool isCompleted) async {
    await DatabaseService.updateTaskCompletion(id, isCompleted);
    await loadTasks(); // reschedules alerts
  }

  void clearChat() {
    _chatMessages = [];
    notifyListeners();
  }

  /// Process a local audio file from SD card sync
  /// Returns the transcript text
  Future<String> processLocalAudioFile(String filePath) async {
    debugPrint('Processing local audio file: $filePath');

    // Read the audio data
    final audioData = await SdCardSyncService.readAudioFile(filePath);
    if (audioData == null || audioData.isEmpty) {
      throw Exception('Failed to read audio file');
    }

    debugPrint('Read ${audioData.length} bytes of audio data');

    // Determine codec from filename
    final isOpus = filePath.contains('opus');

    // If Opus, decode to PCM first
    List<int> pcmData;
    if (isOpus) {
      final decoder = OpusDecoderService();
      await decoder.initialize();

      // Decode Opus frames
      pcmData = [];
      int offset = 0;
      while (offset < audioData.length) {
        // Each frame is prefixed with 4-byte length
        if (offset + 4 > audioData.length) break;

        final frameLength =
            audioData[offset] |
            (audioData[offset + 1] << 8) |
            (audioData[offset + 2] << 16) |
            (audioData[offset + 3] << 24);
        offset += 4;

        if (offset + frameLength > audioData.length) break;

        final frame = audioData.sublist(offset, offset + frameLength);
        final decoded = decoder.decode(Uint8List.fromList(frame));
        if (decoded != null) {
          pcmData.addAll(decoded);
        }
        offset += frameLength;
      }

      decoder.dispose();
      debugPrint('Decoded ${pcmData.length} bytes of PCM audio');
    } else {
      pcmData = audioData.toList();
    }

    // Transcribe on the phone (old placeholders never produced text), with
    // timed segments, on a background isolate.
    final modelDir = await SherpaService().ensureModel();
    final segments = await SherpaService.transcribeInBackground(
      modelDir,
      Uint8List.fromList(pcmData),
    );
    final transcript = segments.map((s) => s.text).join(' ');

    if (segments.isNotEmpty) {
      final seconds = pcmData.length / 2 / 16000;
      final conversation = Conversation(
        id: const Uuid().v4(),
        // Legacy firmware has no clock: assume it ended when it was synced.
        createdAt: DateTime.now().subtract(Duration(milliseconds: (seconds * 1000).round())),
        title: 'SD card recording (time approximate)',
        segments: segments,
      );
      await _summarizeAndSave(conversation);
    }

    return transcript;
  }




  Future<void> startAudioTest() async {
    if (_isTestingAudio) return;

    // Ensure listening is active
    if (!_isListening) {
      if (SettingsService.savedDeviceId.isNotEmpty) {
        await scanAndConnectToSavedDevice();
        await Future.delayed(const Duration(seconds: 1)); // Wait for connection
      }
      if (_deviceState == DeviceConnectionState.connected) {
        await startListening();
      } else {
        notifyListeners(); // Error?
        return;
      }
    }

    debugPrint('Starting Audio Test...');
    _isTestingAudio = true;
    _testAudioBuffer.clear();
    notifyListeners();

    // Record for 3 seconds
    Future.delayed(const Duration(seconds: 3), () async {
      debugPrint(
        'Audio Test Recording finished. Buffer size: ${_testAudioBuffer.length}',
      );
      _isTestingAudio = false;
      notifyListeners();

      if (_testAudioBuffer.isNotEmpty) {
        await _playBackTestAudio();
      }
    });
  }

  Future<void> _playBackTestAudio() async {
    try {
      final tempDir = await getTemporaryDirectory();
      final tempFile = File('${tempDir.path}/test_audio.wav');

      // Create WAV header
      final pcmData = Uint8List.fromList(_testAudioBuffer);
      final header = _buildWavHeader(pcmData.length);
      final wavData = BytesBuilder();
      wavData.add(header);
      wavData.add(pcmData);

      await tempFile.writeAsBytes(wavData.toBytes());
      debugPrint('Playing back audio test file: ${tempFile.path}');

      await _audioPlayer.play(DeviceFileSource(tempFile.path));
    } catch (e) {
      debugPrint('Audio playback error: $e');
    }
  }

  Uint8List _buildWavHeader(int dataSize) {
    const sampleRate = 16000;
    const channels = 1;
    const bitsPerSample = 16;
    final fileSize = dataSize + 36;
    final byteRate = sampleRate * channels * bitsPerSample ~/ 8;
    final blockAlign = channels * bitsPerSample ~/ 8;

    final header = BytesBuilder();
    header.add('RIFF'.codeUnits);
    header.add(_int32ToBytes(fileSize));
    header.add('WAVE'.codeUnits);
    header.add('fmt '.codeUnits);
    header.add(_int32ToBytes(16));
    header.add(_int16ToBytes(1));
    header.add(_int16ToBytes(channels));
    header.add(_int32ToBytes(sampleRate));
    header.add(_int32ToBytes(byteRate));
    header.add(_int16ToBytes(blockAlign));
    header.add(_int16ToBytes(bitsPerSample));
    header.add('data'.codeUnits);
    header.add(_int32ToBytes(dataSize));
    return header.toBytes();
  }

  Uint8List _int32ToBytes(int value) =>
      Uint8List(4)..buffer.asByteData().setInt32(0, value, Endian.little);
  Uint8List _int16ToBytes(int value) =>
      Uint8List(2)..buffer.asByteData().setInt16(0, value, Endian.little);

  Timer?
  _doubleTapTimer; // Keep mainly for debouncing if needed, but logic is now state-driven

  // Audio Buffering for Hold-to-Ask
  List<int> _voiceCommandBuffer = [];
  bool _isCollectingVoiceCommand = false;

  void _handleButtonPress(List<int> data) async {
    if (data.isEmpty) return;
    debugPrint("Raw Button Data (length ${data.length}): $data");

    if (data.length < 4) {
      debugPrint("Button Data too short, ignoring.");
      return;
    }

    // Debounce - prevent multiple button events from being processed too quickly
    if (_isProcessingButtonEvent) {
      debugPrint("Button event blocked - still processing previous event");
      return;
    }
    _isProcessingButtonEvent = true;

    // Parse button state exactly as Omi reference does
    // Little Endian Uint32: [2, 0, 0, 0] -> 2
    final buttonState = ByteData.view(
      Uint8List.fromList(data.sublist(0, 4).reversed.toList()).buffer,
    ).getUint32(0);
    debugPrint("Button State Parsed: $buttonState");

    // Taps (1 = single, 2 = double) are added up over a short window, so
    // three quick taps (2+1 or 1+2) can mean "talk to Claude".
    if (buttonState == 1 || buttonState == 2) {
      dlog('button: ${buttonState == 2 ? 'double' : 'single'} tap');
      _tapCounter.add(buttonState);
      _isProcessingButtonEvent = false;
      return;
    }

    // STATE 4: Short Press End (Not used with toggle - ignore)
    if (buttonState == 4) {
      debugPrint("Short Press End (State 4) - Ignored (using toggle)");
      _isProcessingButtonEvent = false;
      return;
    }

    // STATE 3: Long Press Start (Disabled - now turns off device in new firmware)
    if (buttonState == 3) {
      debugPrint("Long Press Detected (State 3) - Disabled for AI Query");
      _isProcessingButtonEvent = false;
      return;
    }

    // STATE 5: Long Press End
    if (buttonState == 5) {
      debugPrint("Long Press Ended (State 5) - Ignoring (long press disabled)");
      _isProcessingButtonEvent = false;
      return;
    }
  }

  // === Pendant gestures ===

  late final TapCounter _tapCounter = TapCounter((taps) {
    dlog('button: gesture of $taps taps');
    if (taps >= 3) {
      _isTalkActive ? _endTalk('triple tap') : _startTalk();
    } else if (_isTalkActive) {
      _endTalk('tap');
    } else if (taps == 2) {
      _onDoubleTap();
    } else {
      _onSingleTap();
    }
  });

  /// Double tap → voice reminder ("call Sam tomorrow at 3"). A second double
  /// tap ends the capture early.
  Future<void> _onDoubleTap() async {
    if (_isReminderCaptureActive) {
      await _finishReminderCapture();
    } else {
      await _startReminderCapture();
    }
  }

  /// Single tap: finishes a reminder capture, otherwise toggles Ask mode.
  Future<void> _onSingleTap() async {
    // A tap while a reminder is being captured finishes the reminder
    // (it used to start Ask mode instead, and the reminder was lost).
    if (_isReminderCaptureActive) {
      await _finishReminderCapture();
      return;
    }
    if (_isHoldToAskActive) {
      // Second click - end AI query and process
      debugPrint("Short Press (State 1): Ending AI Query");
      HapticFeedback.lightImpact(); // Confirm end (Phone)
      _bleService.triggerHaptic(1); // Confirm end (Omi - Short 20ms)

      // Wait to capture trailing audio
      await Future.delayed(const Duration(milliseconds: 1500));

      _isHoldToAskActive = false;
      _isCollectingVoiceCommand = false;
      notifyListeners();

      debugPrint("Final Query Transcript: '$_aiQueryTranscript'");

      _isAiQueryProcessing = true;

      await _processAiQuery();

      _isAiQueryProcessing = false;
      _buttonPressStartTime = null;
      _voiceCommandBuffer = [];
    } else {
      // First click - start AI query
      debugPrint("Short Press (State 1): Starting AI Query");
      HapticFeedback.mediumImpact(); // Confirm start (Phone)
      _bleService.triggerHaptic(2); // Confirm start (Omi - Medium 50ms)
      _buttonPressStartTime = DateTime.now();
      _isHoldToAskActive = true;
      _aiQueryTranscript = '';

      _isCollectingVoiceCommand = true;
      _voiceCommandBuffer = [];

      if (!_isListening) {
        await _bleService.startAudioStream();
        if (_audioSubscription == null) {
          _audioSubscription = _bleService.audioStream.listen(
            _handleOmiAudioData,
          );
        }
        startListening();
      }

      notifyListeners();
    }
  }

  // === Talking to Claude (pendant triple tap) ===

  static const talkQuietAfterSpeech = Duration(milliseconds: 1500);
  static const talkIdleTimeout = Duration(seconds: 30);
  static const _speechChannel = MethodChannel('omilocal/speech');

  bool _isTalkActive = false;
  bool get isTalkActive => _isTalkActive;

  /// "Listening", "Thinking" or "Speaking" while talking to Claude.
  String _talkStatus = '';
  String get talkStatus => _talkStatus;
  String _talkLastQuestion = '';
  String get talkLastQuestion => _talkLastQuestion;
  String _talkLastReply = '';
  String get talkLastReply => _talkLastReply;

  ClaudeTalk? _talk;
  String _talkHeard = '';
  bool _talkBusy = false; // thinking or speaking: what the pendant hears is ignored
  bool _talkSending = false;
  Timer? _talkQuietTimer;
  Timer? _talkIdleTimer;

  /// Starts a talk from the app (the Live tab button) as a triple tap would.
  Future<void> toggleTalk() => _isTalkActive ? _endTalk('button') : _startTalk();

  Future<void> _startTalk() async {
    if (SettingsService.claudeApiKey.isEmpty) {
      dlog('talk: no Claude API key');
      _bleService.triggerHaptic(1);
      NotificationService().showAiResponse('Add a Claude API key in Settings to talk to Claude.');
      return;
    }
    if (_isReminderCaptureActive) await _finishReminderCapture();
    // Words spoken before the taps belong to the conversation.
    await _flushTranscribers();
    _talk = ClaudeTalk();
    _talkHeard = '';
    _talkLastQuestion = '';
    _talkLastReply = '';
    _talkBusy = true; // until the spoken cue is done
    _isTalkActive = true;
    _talkStatus = 'Listening';
    HapticFeedback.mediumImpact();
    _bleService.triggerHaptic(2);
    dlog('talk: started (listening=$_isListening)');
    notifyListeners();
    if (!_isListening) {
      try {
        await startListening();
      } catch (e) {
        dlog('talk: could not start listening: $e');
      }
    }
    // Say so out loud: the pendant's buzz is easy to miss.
    await _speak('Claude here.');
    if (!_isTalkActive) return;
    await _flushTranscribers(); // drop the cue the pendant heard
    _talkHeard = '';
    _talkBusy = false;
    _armTalkIdle();
    notifyListeners();
  }

  void _armTalkIdle() {
    _talkIdleTimer?.cancel();
    _talkIdleTimer = Timer(talkIdleTimeout, () => _endTalk('quiet for ${talkIdleTimeout.inSeconds} s'));
  }

  void _onTalkSpeech(List<TranscriptSegment> segments) {
    if (_talkBusy) return; // Claude's own voice, or words while it thinks
    for (final s in segments) {
      final t = s.text.trim();
      if (t.isNotEmpty) _talkHeard += ' $t';
    }
    if (_talkHeard.trim().isEmpty) return;
    _talkIdleTimer?.cancel();
    _talkQuietTimer?.cancel();
    _talkQuietTimer = Timer(talkQuietAfterSpeech, _sendTalk);
    notifyListeners();
  }

  Future<void> _sendTalk() async {
    if (!_isTalkActive || _talkBusy || _talkSending) return;
    _talkSending = true;
    try {
      await _flushTranscribers(); // the last words of the question
    } finally {
      _talkSending = false;
    }
    if (!_isTalkActive || _talkBusy) return;
    _talkQuietTimer?.cancel();
    final question = _talkHeard.trim();
    _talkHeard = '';
    if (question.isEmpty) return;
    _talkBusy = true;
    _talkLastQuestion = question;
    _talkStatus = 'Thinking';
    _bleService.triggerHaptic(1);
    notifyListeners();
    final sw = Stopwatch()..start();
    String reply;
    try {
      reply = await _talk!.say(question);
      dlog('talk: asked ${question.length} chars, reply ${reply.length} chars in ${sw.elapsedMilliseconds} ms');
    } catch (e) {
      dlog('talk: failed after ${sw.elapsedMilliseconds} ms: $e');
      reply = e is ClaudeException ? e.message : "Sorry, something went wrong.";
    }
    if (!_isTalkActive) return; // ended while Claude was thinking
    _talkLastReply = reply;
    _talkStatus = 'Speaking';
    notifyListeners();
    await _speak(reply);
    if (!_isTalkActive) return;
    // Drop what the pendant picked up of the reply before listening again.
    await Future.delayed(const Duration(milliseconds: 400));
    await _flushTranscribers();
    _talkHeard = '';
    _talkBusy = false;
    _talkStatus = 'Listening';
    _armTalkIdle();
    notifyListeners();
  }

  Future<void> _speak(String text) async {
    final sw = Stopwatch()..start();
    try {
      await _speechChannel.invokeMethod('speak', text);
      dlog('talk: spoke ${text.length} chars in ${sw.elapsedMilliseconds} ms');
    } catch (e) {
      dlog('talk: speech failed: $e');
      NotificationService().showAiResponse(text);
    }
  }

  bool _talkEnding = false;

  Future<void> _endTalk(String why) async {
    if (!_isTalkActive || _talkEnding) return;
    _talkEnding = true;
    _talkQuietTimer?.cancel();
    _talkIdleTimer?.cancel();
    _talkBusy = true; // words still in the transcriber are dropped, not saved
    final turns = (_talk?.messages.length ?? 0) ~/ 2;
    final thinking = _talkStatus == 'Thinking';
    _talk?.close(); // cancels a question still waiting for its answer
    _talk = null;
    try {
      await _speechChannel.invokeMethod('stop');
    } catch (_) {}
    HapticFeedback.lightImpact();
    _bleService.triggerHaptic(1);
    dlog('talk: ended ($why, $turns turns${thinking ? ', answer cancelled' : ''})');
    _talkStatus = 'Ending';
    notifyListeners();
    // Said while still "talking", so the pendant hearing it isn't recorded.
    await _speak(thinking ? 'Cancelled. Bye.' : 'Bye.');
    await _flushTranscribers();
    _isTalkActive = false;
    _talkEnding = false;
    _talkBusy = false;
    _talkHeard = '';
    _talkStatus = '';
    notifyListeners();
  }

  // Audio Data Handler for Omi device (Opus encoded)
  void _handleOmiAudioData(Uint8List audioData) {
    // Omi device audio has a 3-byte header that needs to be trimmed
    if (audioData.length <= 3) return;
    final trimmedAudio = audioData.sublist(3);

    // Keep the Opus frames: reminder speech for its own second pass, other
    // speech for the conversation's second pass.
    if (_isReminderCaptureActive) {
      _reminderFrames.add(Uint8List.fromList(trimmedAudio));
    } else if (_isTalkActive) {
      // Talking to Claude: not part of the conversation, so not kept.
    } else if (_liveAudio != null &&
        SettingsService.refineEnabled &&
        _currentConversation != null &&
        !_isTestingAudio &&
        !_isAiQueryProcessing) {
      _liveAudio!.append(_currentConversation!.id, Uint8List.fromList(trimmedAudio));
    }

    // BUFFER for Voice Command if active
    if (_isCollectingVoiceCommand) {
      _voiceCommandBuffer.addAll(trimmedAudio);
    }

    // Decode Opus to PCM (needed for Sherpa and Debug Playback)
    final pcmData = _opusDecoder?.decode(trimmedAudio);

    if (_isTestingAudio) {
      if (pcmData != null) _testAudioBuffer.addAll(pcmData);
    } else {
      // PAUSE: If AI is processing a query, ignore incoming audio for the main conversation
      if (_isAiQueryProcessing) return;

      // Route to active transcription service
      final transcriptionMode = SettingsService.transcriptionMode;
      switch (transcriptionMode) {
        case 'sherpa':
          if (pcmData != null) _sherpaService?.addAudio(pcmData);
          break;
        case 'whisper':
          if (pcmData != null) _whisperService?.addAudio(pcmData);
          break;
        default: // cloud
          // Deepgram expects Opus when encoding='opus'
          if (_deepgramService != null) {
            _deepgramService?.sendAudio(trimmedAudio);
          }
      }
    }
  }

  // Audio Data Handler for phone microphone (raw PCM16)
  void _handlePhoneMicAudioData(Uint8List audioData) {
    if (audioData.isEmpty) return;

    // Create a properly aligned copy of the audio data
    // This is needed because Int16List.view requires proper buffer alignment
    final alignedData = Uint8List.fromList(audioData);

    // Route to active transcription service
    final transcriptionMode = SettingsService.transcriptionMode;
    switch (transcriptionMode) {
      case 'sherpa':
        _sherpaService?.addAudio(alignedData);
        break;
      case 'whisper':
        _whisperService?.addAudio(alignedData);
        break;
      default: // cloud
        // Deepgram expects linear16 when encoding='linear16'
        if (_deepgramService != null) {
          _deepgramService?.sendAudio(alignedData);
        }
    }
  }

  Future<void> _processAiQuery() async {
    final query = _aiQueryTranscript.trim();
    if (query.isEmpty) {
      NotificationService().showAiResponse(
        "I couldn't hear that. Please try again.",
      );
      return;
    }

    if (!SettingsService.hasAiServer) {
      NotificationService().showAiResponse(
        "Set up an AI server in Settings to use Hold-to-Ask.",
      );
      return;
    }

    // Notify user we are processing
    if (SettingsService.notifyProcessing) {
      NotificationService().showAiResponse("Processing: $query");
    }

    _aiService = AiService();

    try {
      // Chat
      final response = await _aiService!.chat(
        userMessage: query,
        conversationContext:
            "You are Omi, a helpful AI wearable assistant. Your responses are on notifications, so they MUST be extremely concise. Aim for just the answer. Navigate straight to the point. No fluff.",
      );

      debugPrint('AI Response: $response');
      NotificationService().showAiResponse(response);
    } catch (e) {
      debugPrint("AI Query failed: $e");
      NotificationService().showAiResponse(
        "Failed to process question. Please try again.",
      );
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    dlog('app: $state (pendant ${_deviceState.name}, listening=$_isListening)');
    if (state == AppLifecycleState.paused) {
      // Keep only what live recording needs in memory while in the background.
      RefineService.instance.paused = true;
      offlineSync.paused = true;
      unawaited(ParakeetService.shutdown());
    }
    // iOS pauses CPU work in the background; finish offline audio on return.
    if (state == AppLifecycleState.resumed) {
      RefineService.instance.paused = false;
      offlineSync.paused = false;
      unawaited(applyReminderActions());
      unawaited(offlineSync.processPending(deviceKey: SettingsService.savedDeviceId));
      unawaited(refine.process());
    }
    _appLifecycleState = state;
    debugPrint('App lifecycle state: $state');

    if (state == AppLifecycleState.resumed) {
      NotificationService().resetGlobalBadge();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _reconnectTimer?.cancel();
    _stateSubscription?.cancel();
    _audioSubscription?.cancel();
    _buttonSubscription?.cancel();
    _silenceTimer?.cancel();
    _bleService.dispose();
    _deepgramService?.disconnect();
    _audioPlayer.dispose();
    super.dispose();
  }
}
