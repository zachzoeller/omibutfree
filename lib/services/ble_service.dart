/// BLE service for Omi device connection
import 'dart:async';
import 'dart:typed_data';
import 'package:flutter/foundation.dart';
import 'debug_log.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'ring_protocol.dart';
import 'ring_sync.dart';

// Omi device UUIDs (extracted from original app)
const String omiServiceUuid = '19b10000-e8f2-537e-4f6c-d104768a1214';
const String audioDataStreamCharacteristicUuid = '19b10001-e8f2-537e-4f6c-d104768a1214';
const String audioCodecCharacteristicUuid = '19b10002-e8f2-537e-4f6c-d104768a1214';
const String batteryServiceUuid = '0000180f-0000-1000-8000-00805f9b34fb';
const String batteryLevelCharacteristicUuid = '00002a19-0000-1000-8000-00805f9b34fb';
const String settingsServiceUuid = '19b10010-e8f2-537e-4f6c-d104768a1214';
const String settingsDimRatioCharacteristicUuid = '19b10011-e8f2-537e-4f6c-d104768a1214';
const String settingsMicGainCharacteristicUuid = '19b10012-e8f2-537e-4f6c-d104768a1214';
const String speakerDataStreamServiceUuid = 'cab1ab95-2ea5-4f4d-bb56-874b72cfc984';
const String speakerDataStreamCharacteristicUuid = 'cab1ab96-2ea5-4f4d-bb56-874b72cfc984';
const String buttonServiceUuid = '23ba7924-0000-1000-7450-346eac492e92';
const String buttonTriggerCharacteristicUuid = '23ba7925-0000-1000-7450-346eac492e92';

// Device Info Service
const String deviceInformationServiceUuid = '0000180a-0000-1000-8000-00805f9b34fb';
const String modelNumberCharacteristicUuid = '00002a24-0000-1000-8000-00805f9b34fb';
const String firmwareRevisionCharacteristicUuid = '00002a26-0000-1000-8000-00805f9b34fb';
const String hardwareRevisionCharacteristicUuid = '00002a27-0000-1000-8000-00805f9b34fb';
const String manufacturerNameCharacteristicUuid = '00002a29-0000-1000-8000-00805f9b34fb';

// Storage Service
const String storageDataStreamServiceUuid = '30295780-4301-eabd-2904-2849adfeae43';
const String storageDataStreamCharacteristicUuid = '30295781-4301-eabd-2904-2849adfeae43';
const String storageReadControlCharacteristicUuid = '30295782-4301-eabd-2904-2849adfeae43';

// Audio Codec IDs
enum BleAudioCodec {
  pcm8(1),
  opus(20),
  opusFS320(21);

  final int codecId;
  const BleAudioCodec(this.codecId);

  int getFramesPerSecond() {
    switch (this) {
      case BleAudioCodec.pcm8:
        return 100;
      case BleAudioCodec.opus:
        return 100;
      case BleAudioCodec.opusFS320:
        return 50;
    }
  }

  int getFrameSize() {
    switch (this) {
      case BleAudioCodec.pcm8:
        return 160;
      case BleAudioCodec.opus:
        return 160;
      case BleAudioCodec.opusFS320:
        return 320;
    }
  }

  int getFramesLengthInBytes() {
    switch (this) {
      case BleAudioCodec.pcm8:
        return 160;
      case BleAudioCodec.opus:
        return 80;
      case BleAudioCodec.opusFS320:
        return 120;
    }
  }
}

enum DeviceConnectionState {
  disconnected,
  connecting,
  connected,
}

class BleDevice {
  final BluetoothDevice device;
  final String name;
  final int rssi;

  BleDevice({
    required this.device,
    required this.name,
    required this.rssi,
  });
}

class BleService {
  static final BleService _instance = BleService._internal();
  factory BleService() => _instance;
  BleService._internal();

  BluetoothDevice? _connectedDevice;
  BluetoothCharacteristic? _audioCharacteristic;
  StreamSubscription? _audioSubscription;
  StreamSubscription? _connectionSubscription;
  StreamSubscription? _buttonValueSubscription;

  /// The pendant we hold a (pending) connection to, connected or not.
  BluetoothDevice? _target;

  DeviceConnectionState _state = DeviceConnectionState.disconnected;
  DeviceConnectionState get state => _state;

  final _stateController = StreamController<DeviceConnectionState>.broadcast();
  Stream<DeviceConnectionState> get stateStream => _stateController.stream;

  final _audioController = StreamController<Uint8List>.broadcast();
  Stream<Uint8List> get audioStream => _audioController.stream;

  final _batteryController = StreamController<int>.broadcast();
  Stream<int> get batteryStream => _batteryController.stream;

  final _buttonController = StreamController<List<int>>.broadcast();
  Stream<List<int>> get buttonStream => _buttonController.stream;

  bool get isConnected => _state == DeviceConnectionState.connected;
  String? get connectedDeviceId => _connectedDevice?.remoteId.str;
  String? get connectedDeviceName => _connectedDevice?.platformName;

  /// Try to connect to a previously saved device by its remote ID
  Future<bool> connectToSavedDevice(String deviceId) async {
    if (deviceId.isEmpty) return false;
    
    try {
      debugPrint('Attempting to reconnect to saved device: $deviceId');
      
      // Wait for Bluetooth adapter to be ready (skip unknown state)
      await FlutterBluePlus.adapterState
          .where((state) => state != BluetoothAdapterState.unknown)
          .first
          .timeout(const Duration(seconds: 10), onTimeout: () => BluetoothAdapterState.off);

      final state = await FlutterBluePlus.adapterState.first;
      if (state != BluetoothAdapterState.on) {
        debugPrint('Bluetooth is not on for auto-connect: $state');
        return false;
      }
      
      // Create device from ID and try to connect
      final device = BluetoothDevice.fromId(deviceId);
      return await connect(device);
    } catch (e) {
      debugPrint('Failed to reconnect to saved device: $e');
      return false;
    }
  }


  /// Scan for Omi devices
  Stream<List<BleDevice>> scanForDevices({Duration timeout = const Duration(seconds: 15)}) async* {
    List<BleDevice> devices = [];

    try {
      // Wait for Bluetooth adapter to be ready (skip unknown state)
      await FlutterBluePlus.adapterState
          .where((state) => state != BluetoothAdapterState.unknown)
          .first
          .timeout(const Duration(seconds: 5), onTimeout: () => BluetoothAdapterState.off);

      final state = await FlutterBluePlus.adapterState.first;
      if (state != BluetoothAdapterState.on) {
        debugPrint('Bluetooth is not on: $state');
        return;
      }

      debugPrint('Starting BLE scan...');
      
      await FlutterBluePlus.startScan(
        timeout: timeout,
        // Don't filter - show all devices so user can pick
        // withServices: [Guid(omiServiceUuid)],
      );

      await for (final results in FlutterBluePlus.scanResults) {
        devices = results
            .where((r) => r.device.platformName.isNotEmpty)
            .where((r) => r.device.platformName.toLowerCase().contains('omi')) // Filter for Omi devices
            .map((r) => BleDevice(
              device: r.device,
              name: r.device.platformName,
              rssi: r.rssi,
            )).toList();
        
        // Sort by signal strength
        devices.sort((a, b) => b.rssi.compareTo(a.rssi));
        
        debugPrint('Found ${devices.length} devices');
        yield devices;
      }
    } catch (e) {
      debugPrint('Scan error: $e');
      yield [];
    }
  }

  /// Stop scanning
  Future<void> stopScan() async {
    await FlutterBluePlus.stopScan();
  }

  /// Connect to the Omi pendant and keep it connected.
  ///
  /// Uses a pending (auto) connection: iOS holds the request open with no
  /// time limit and reconnects by itself whenever the pendant is back in
  /// range, even while the app is in the background or suspended. A dropped
  /// link therefore comes back without the app having to scan, which iOS
  /// doesn't allow in the background without a service filter. Only
  /// [disconnect] cancels it.
  Future<bool> connect(BluetoothDevice device) async {
    if (_target?.remoteId == device.remoteId && _connectionSubscription != null) {
      // Already holding a connection or a pending one for this pendant.
      return isConnected;
    }
    await _connectionSubscription?.cancel();
    _target = device;
    _setState(DeviceConnectionState.connecting);
    dlog('ble: connecting to ${device.remoteId} (auto-reconnect)');

    final ready = Completer<bool>();
    _connectionSubscription = device.connectionState.listen((state) async {
      if (state == BluetoothConnectionState.connected) {
        final ok = await _setUp(device);
        if (!ready.isCompleted) ready.complete(ok);
      } else if (state == BluetoothConnectionState.disconnected) {
        // The stream first replays the last known state; only a link that was
        // up counts as lost.
        if (_connectedDevice != null) _onDisconnected();
      }
    });

    try {
      await device.connect(autoConnect: true, mtu: null);
    } catch (e) {
      dlog('ble: connect request failed: $e');
      await _connectionSubscription?.cancel();
      _connectionSubscription = null;
      _target = null;
      _setState(DeviceConnectionState.disconnected);
      return false;
    }

    // Wait a while for the pendant; if it's away, report disconnected but
    // leave the pending connection in place to complete later.
    final ok = await ready.future.timeout(const Duration(seconds: 15), onTimeout: () => false);
    if (!ok && !isConnected) _setState(DeviceConnectionState.disconnected);
    return ok;
  }

  /// Runs on every (re)connection: find the audio and button characteristics.
  Future<bool> _setUp(BluetoothDevice device) async {
    try {
      final services = await device.discoverServices();

      BluetoothCharacteristic? audio;
      for (var service in services) {
        if (service.uuid.str128 == omiServiceUuid.toLowerCase()) {
          for (var char in service.characteristics) {
            if (char.uuid.str128 == audioDataStreamCharacteristicUuid.toLowerCase()) {
              audio = char;
              break;
            }
          }
        }
      }
      if (audio == null) {
        dlog('ble: audio characteristic not found');
        await disconnect();
        return false;
      }

      for (var service in services) {
        if (service.uuid.str128 == buttonServiceUuid.toLowerCase()) {
          for (var char in service.characteristics) {
            if (char.uuid.str128 == buttonTriggerCharacteristicUuid.toLowerCase()) {
              await _buttonValueSubscription?.cancel();
              await char.setNotifyValue(true);
              _buttonValueSubscription = char.onValueReceived.listen((value) {
                if (value.isNotEmpty) _buttonController.add(value);
              });
              break;
            }
          }
        }
      }

      _connectedDevice = device;
      _audioCharacteristic = audio;
      _setState(DeviceConnectionState.connected);
      dlog('ble: connected');
      return true;
    } catch (e) {
      // Usually the link dropped again during setup; the pending connection
      // brings it back and setup runs again.
      dlog('ble: setup after connect failed: $e');
      return false;
    }
  }

  void _setState(DeviceConnectionState state) {
    if (_state == state) return;
    _state = state;
    _stateController.add(state);
  }

  /// Set Microphone Gain (0-100)
  Future<void> setMicGain(int gain) async {
    if (_connectedDevice == null) return;
    try {
      final services = await _connectedDevice!.discoverServices();
      for (var service in services) {
        if (service.uuid.str128 == settingsServiceUuid) {
          for (var char in service.characteristics) {
             if (char.uuid.str128 == settingsMicGainCharacteristicUuid) {
               await char.write([gain.clamp(0, 100)]);
               debugPrint('Set Mic Gain to $gain');
               return;
             }
          }
        }
      }
    } catch (e) {
      debugPrint('Error setting mic gain: $e');
    }
  }

  /// Get Microphone Gain
  Future<int?> getMicGain() async {
    if (_connectedDevice == null) return null;
    try {
      final services = await _connectedDevice!.discoverServices();
      for (var service in services) {
        if (service.uuid.str128 == settingsServiceUuid) {
          for (var char in service.characteristics) {
             if (char.uuid.str128 == settingsMicGainCharacteristicUuid) {
               final value = await char.read();
               if (value.isNotEmpty) return value[0];
             }
          }
        }
      }
    } catch (e) {
      debugPrint('Error getting mic gain: $e');
    }
    return null;
  }

  /// Set LED Dim Ratio (0-100)
  Future<void> setLedDimRatio(int ratio) async {
    if (_connectedDevice == null) return;
    try {
      final services = await _connectedDevice!.discoverServices();
      for (var service in services) {
        if (service.uuid.str128 == settingsServiceUuid) {
          for (var char in service.characteristics) {
             if (char.uuid.str128 == settingsDimRatioCharacteristicUuid) {
               await char.write([ratio.clamp(0, 100)]);
               debugPrint('Set LED Dim Ratio to $ratio');
               return;
             }
          }
        }
      }
    } catch (e) {
      debugPrint('Error setting LED dim ratio: $e');
    }
  }

  /// Get LED Dim Ratio
  Future<int?> getLedDimRatio() async {
    if (_connectedDevice == null) return null;
    try {
      final services = await _connectedDevice!.discoverServices();
      for (var service in services) {
        if (service.uuid.str128 == settingsServiceUuid) {
          for (var char in service.characteristics) {
             if (char.uuid.str128 == settingsDimRatioCharacteristicUuid) {
               final value = await char.read();
               if (value.isNotEmpty) return value[0];
             }
          }
        }
      }
    } catch (e) {
      debugPrint('Error getting LED dim ratio: $e');
    }
    return null;
  }

  /// Trigger haptic feedback on device (using Speaker Service)
  /// level: 1 (20ms), 2 (50ms), 3 (500ms)
  Future<void> triggerHaptic(int level) async {
    if (_connectedDevice == null) return;
    try {
      final services = await _connectedDevice!.discoverServices();
      for (var service in services) {
        if (service.uuid.str128 == speakerDataStreamServiceUuid) {
          for (var char in service.characteristics) {
             if (char.uuid.str128 == speakerDataStreamCharacteristicUuid) {
               await char.write([level & 0xFF]); 
               debugPrint('Triggered Omi Haptic (Level $level)');
               return;
             }
          }
        }
      }
      debugPrint('Haptic service not found');
    } catch (e) {
      debugPrint('Error triggering haptic: $e');
    }
  }

  /// Start listening for audio data
  Future<void> startAudioStream() async {
    if (_audioCharacteristic == null) return;

    try {
      await _audioCharacteristic!.setNotifyValue(true);
      _audioSubscription = _audioCharacteristic!.onValueReceived.listen((value) {
        if (value.isNotEmpty) {
          _audioController.add(Uint8List.fromList(value));
        }
      });
      debugPrint('Audio stream started');
    } catch (e) {
      debugPrint('Failed to start audio stream: $e');
    }
  }

  /// Stop audio stream
  Future<void> stopAudioStream() async {
    await _audioSubscription?.cancel();
    _audioSubscription = null;
    try {
      await _audioCharacteristic?.setNotifyValue(false);
    } catch (e) {
      debugPrint('Error stopping audio stream: $e');
    }
  }

  /// Get battery level
  Future<int?> getBatteryLevel() async {
    if (_connectedDevice == null) return null;

    try {
      final services = await _connectedDevice!.discoverServices();
      for (var service in services) {
        if (service.uuid.str128 == batteryServiceUuid) {
          for (var char in service.characteristics) {
            if (char.uuid.str128 == batteryLevelCharacteristicUuid) {
              final value = await char.read();
              if (value.isNotEmpty) {
                return value[0];
              }
            }
          }
        }
      }
    } catch (e) {
      debugPrint('Failed to read battery: $e');
    }
    return null;
  }

  /// Disconnect from the pendant and stop reconnecting to it.
  Future<void> disconnect() async {
    await stopAudioStream();
    await _connectionSubscription?.cancel();
    _connectionSubscription = null;
    await _buttonValueSubscription?.cancel();
    _buttonValueSubscription = null;

    try {
      // Also cancels the pending auto-reconnect.
      await (_target ?? _connectedDevice)?.disconnect();
    } catch (e) {
      debugPrint('Error disconnecting: $e');
    }

    dlog('ble: disconnected by the app');
    _target = null;
    _connectedDevice = null;
    _audioCharacteristic = null;
    _setState(DeviceConnectionState.disconnected);
  }

  /// The link dropped (out of range, pendant off, radio trouble). The pending
  /// connection stays, so iOS reconnects when it can.
  void _onDisconnected() {
    final reason = _connectedDevice?.disconnectReason;
    dlog('ble: link lost (${reason?.code} ${reason?.description}); waiting for auto-reconnect');
    _audioSubscription?.cancel();
    _audioSubscription = null;
    _connectedDevice = null;
    _audioCharacteristic = null;
    _setState(DeviceConnectionState.disconnected);
  }

  /// Get device information from Omi device
  Future<Map<String, String>> getDeviceInfo() async {
    if (_connectedDevice == null) return {};
    Map<String, String> deviceInfo = {};

    try {
      final services = await _connectedDevice!.discoverServices();
      for (var service in services) {
        if (service.uuid.str128 == deviceInformationServiceUuid) {
           for (var char in service.characteristics) {
             final uuid = char.uuid.str128;
             if (uuid == modelNumberCharacteristicUuid) {
               final val = await char.read();
               if (val.isNotEmpty) deviceInfo['Model'] = String.fromCharCodes(val);
             } else if (uuid == firmwareRevisionCharacteristicUuid) {
               final val = await char.read();
               if (val.isNotEmpty) deviceInfo['Firmware'] = String.fromCharCodes(val);
             } else if (uuid == hardwareRevisionCharacteristicUuid) {
               final val = await char.read();
               if (val.isNotEmpty) deviceInfo['Hardware'] = String.fromCharCodes(val);
             } else if (uuid == manufacturerNameCharacteristicUuid) {
               final val = await char.read();
               if (val.isNotEmpty) deviceInfo['Manufacturer'] = String.fromCharCodes(val);
             }
           }
        }
      }
    } catch (e) {
      debugPrint('Error getting device info: $e');
    }
    return deviceInfo;
  }

  // =============== SD Card / Storage Methods ===============

  /// Get audio codec from the Omi device
  Future<BleAudioCodec> getAudioCodec() async {
    if (_connectedDevice == null) return BleAudioCodec.pcm8;
    
    try {
      final services = await _connectedDevice!.discoverServices();
      for (var service in services) {
        if (service.uuid.str128 == omiServiceUuid.toLowerCase()) {
          for (var char in service.characteristics) {
            if (char.uuid.str128 == audioCodecCharacteristicUuid.toLowerCase()) {
              final codecValue = await char.read();
              if (codecValue.isNotEmpty) {
                final codecId = codecValue[0];
                switch (codecId) {
                  case 1: return BleAudioCodec.pcm8;
                  case 20: return BleAudioCodec.opus;
                  case 21: return BleAudioCodec.opusFS320;
                  default: return BleAudioCodec.pcm8;
                }
              }
            }
          }
        }
      }
    } catch (e) {
      debugPrint('Error reading audio codec: $e');
    }
    return BleAudioCodec.pcm8;
  }

  /// Get storage list (returns total bytes and offset if available)
  Future<List<int>> getStorageList() async {
    if (_connectedDevice == null) {
      debugPrint('getStorageList: No connected device');
      return [];
    }
    
    try {
      final services = await _connectedDevice!.discoverServices();
      debugPrint('getStorageList: Discovered ${services.length} services');
      
      // Log all service UUIDs to help debug
      for (var service in services) {
        debugPrint('  Service: ${service.uuid}');
      }
      
      for (var service in services) {
        if (service.uuid.str128 == storageDataStreamServiceUuid.toLowerCase()) {
          debugPrint('getStorageList: Found storage service!');
          for (var char in service.characteristics) {
            debugPrint('  Characteristic: ${char.uuid}');
            if (char.uuid.str128 == storageReadControlCharacteristicUuid.toLowerCase()) {
              debugPrint('getStorageList: Found storage control characteristic, reading...');
              final storageValue = await char.read();
              debugPrint('getStorageList: Read ${storageValue.length} bytes');
              
              List<int> storageLengths = [];
              if (storageValue.isNotEmpty) {
                int totalEntries = (storageValue.length / 4).toInt();
                debugPrint('Storage list: $totalEntries items');
                
                for (int i = 0; i < totalEntries; i++) {
                  int baseIndex = i * 4;
                  var result = ((storageValue[baseIndex] |
                              (storageValue[baseIndex + 1] << 8) |
                              (storageValue[baseIndex + 2] << 16) |
                              (storageValue[baseIndex + 3] << 24)) &
                          0xFFFFFFFF)
                      .toSigned(32);
                  storageLengths.add(result);
                }
              }
              debugPrint('Storage lengths: $storageLengths');
              return storageLengths;
            }
          }
        }
      }
      debugPrint('getStorageList: Storage service not found on this device');
    } catch (e) {
      debugPrint('Error reading storage list: $e');
    }
    return [];
  }

  /// Check if SD card storage is available
  Future<bool> hasStorageSupport() async {
    final storageList = await getStorageList();
    return storageList.isNotEmpty;
  }

  /// Write command to storage (for reading or clearing)
  /// command: 0 = start reading, 1 = clear/acknowledge
  Future<bool> writeToStorage(int fileNum, int command, int offset) async {
    if (_connectedDevice == null) return false;
    
    try {
      final services = await _connectedDevice!.discoverServices();
      for (var service in services) {
        if (service.uuid.str128 == storageDataStreamServiceUuid.toLowerCase()) {
          for (var char in service.characteristics) {
            if (char.uuid.str128 == storageDataStreamCharacteristicUuid.toLowerCase()) {
              debugPrint('Writing to storage: file=$fileNum, cmd=$command, offset=$offset');
              
              var offsetBytes = [
                (offset >> 24) & 0xFF,
                (offset >> 16) & 0xFF,
                (offset >> 8) & 0xFF,
                offset & 0xFF,
              ];
              
              await char.write([
                command & 0xFF, 
                fileNum & 0xFF, 
                offsetBytes[0], 
                offsetBytes[1], 
                offsetBytes[2], 
                offsetBytes[3]
              ], withoutResponse: false);
              return true;
            }
          }
        }
      }
    } catch (e) {
      debugPrint('Error writing to storage: $e');
    }
    return false;
  }

  final _storageController = StreamController<List<int>>.broadcast();
  Stream<List<int>> get storageStream => _storageController.stream;
  StreamSubscription? _storageSubscription;
  BluetoothCharacteristic? _storageCharacteristic;

  /// Start listening for storage data stream
  Future<StreamSubscription?> startStorageStream() async {
    if (_connectedDevice == null) return null;
    
    try {
      final services = await _connectedDevice!.discoverServices();
      for (var service in services) {
        if (service.uuid.str128 == storageDataStreamServiceUuid.toLowerCase()) {
          for (var char in service.characteristics) {
            if (char.uuid.str128 == storageDataStreamCharacteristicUuid.toLowerCase()) {
              _storageCharacteristic = char;
              await char.setNotifyValue(true);
              _storageSubscription = char.onValueReceived.listen((value) {
                if (value.isNotEmpty) {
                  _storageController.add(value);
                }
              });
              debugPrint('Storage stream started');
              return _storageSubscription;
            }
          }
        }
      }
    } catch (e) {
      debugPrint('Error starting storage stream: $e');
    }
    return null;
  }

  /// Stop storage stream
  Future<void> stopStorageStream() async {
    await _storageSubscription?.cancel();
    _storageSubscription = null;
    try {
      await _storageCharacteristic?.setNotifyValue(false);
    } catch (e) {
      debugPrint('Error stopping storage stream: $e');
    }
    _storageCharacteristic = null;
  }

  void dispose() {
    _stateController.close();
    _audioController.close();
    _batteryController.close();
    _buttonController.close();
    _storageController.close();
    _storageSubscription?.cancel();
  }

  // =============== Offline storage (ring, firmware 3.0.20+) and clock ===============

  Future<BluetoothCharacteristic?> _findCharacteristic(String serviceUuid, String charUuid) async {
    if (_connectedDevice == null) return null;
    final services = _connectedDevice!.servicesList.isNotEmpty
        ? _connectedDevice!.servicesList
        : await _connectedDevice!.discoverServices();
    for (final s in services) {
      if (s.uuid.str128 != serviceUuid) continue;
      for (final c in s.characteristics) {
        if (c.uuid.str128 == charUuid) return c;
      }
    }
    return null;
  }

  /// Firmware revision string, e.g. "3.0.21", or null if unavailable.
  Future<String?> readFirmwareVersion() async {
    try {
      final c = await _findCharacteristic(deviceInformationServiceUuid, firmwareRevisionCharacteristicUuid);
      if (c == null) return null;
      final v = await c.read();
      return v.isEmpty ? null : String.fromCharCodes(v).trim();
    } catch (e) {
      debugPrint('readFirmwareVersion failed: $e');
      return null;
    }
  }

  /// Sets the pendant's clock to now. Without it, newer firmware can't date
  /// offline audio (and some versions discard it). Returns false if the
  /// pendant has no time-sync service (older firmware).
  Future<bool> syncTime() async {
    try {
      final c = await _findCharacteristic(RingProtocol.timeSyncServiceUuid, RingProtocol.timeSyncWriteCharUuid);
      if (c == null) return false;
      await c.write(RingProtocol.encodeTimeSync(DateTime.now()), withoutResponse: false);
      debugPrint('Pendant clock set');
      return true;
    } catch (e) {
      debugPrint('syncTime failed: $e');
      return false;
    }
  }

  Future<RingStatus?> readRingStatus() async {
    try {
      final c = await _findCharacteristic(RingProtocol.storageServiceUuid, RingProtocol.statusCharUuid);
      if (c == null) return null;
      return RingProtocol.parseStatus(await c.read());
    } catch (e) {
      debugPrint('readRingStatus failed: $e');
      return null;
    }
  }

  /// Subscribes to the storage control characteristic and returns a link for
  /// RingSyncSession, or null if the pendant has no offline storage.
  Future<BleStorageLink?> openStorageLink() async {
    final control = await _findCharacteristic(RingProtocol.storageServiceUuid, RingProtocol.controlCharUuid);
    final status = await _findCharacteristic(RingProtocol.storageServiceUuid, RingProtocol.statusCharUuid);
    if (control == null || status == null) return null;
    final link = BleStorageLink(control, status);
    await control.setNotifyValue(true);
    return link;
  }
}

class BleStorageLink implements StorageLink {
  final BluetoothCharacteristic _control;
  final BluetoothCharacteristic _status;
  BleStorageLink(this._control, this._status);

  @override
  Future<List<int>> readStatus() => _status.read();

  @override
  Stream<List<int>> get notifications => _control.onValueReceived;

  @override
  Future<void> writeControl(List<int> data) => _control.write(data, withoutResponse: false);

  Future<void> close() async {
    try {
      await _control.setNotifyValue(false);
    } catch (_) {}
  }
}
