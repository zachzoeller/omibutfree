import AVFoundation
import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    registerBackupExclusionChannel(engineBridge.pluginRegistry)
    registerSpeechChannel(engineBridge.pluginRegistry)
  }

  private let speech = Speech()

  /// Reads Claude's replies aloud: speak(text) returns once speaking is done
  /// (or was stopped); stop() cuts it short.
  private func registerSpeechChannel(_ registry: FlutterPluginRegistry) {
    guard let registrar = registry.registrar(forPlugin: "OmiSpeech") else { return }
    let channel = FlutterMethodChannel(name: "omilocal/speech", binaryMessenger: registrar.messenger())
    channel.setMethodCallHandler { [speech] call, result in
      switch call.method {
      case "speak":
        guard let text = call.arguments as? String else {
          result(FlutterError(code: "bad_args", message: "speak needs a string", details: nil))
          return
        }
        speech.speak(text) { error in result(error) }
      case "stop":
        speech.stop()
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  /// Lets Dart mark a folder as excluded from iCloud/Finder backups. Setting
  /// the flag on a folder also covers files created in it later.
  private func registerBackupExclusionChannel(_ registry: FlutterPluginRegistry) {
    guard let registrar = registry.registrar(forPlugin: "OmiBackupExclusion") else { return }
    let channel = FlutterMethodChannel(name: "omilocal/backup", binaryMessenger: registrar.messenger())
    channel.setMethodCallHandler { call, result in
      guard call.method == "excludeFromBackup", let path = call.arguments as? String else {
        result(FlutterMethodNotImplemented)
        return
      }
      var url = URL(fileURLWithPath: path, isDirectory: true)
      do {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
        let check = try url.resourceValues(forKeys: [.isExcludedFromBackupKey])
        result(check.isExcludedFromBackup ?? false)
      } catch {
        result(FlutterError(code: "exclude_failed", message: error.localizedDescription, details: path))
      }
    }
  }
}

/// AVSpeechSynthesizer with an audio session that mixes with other audio and
/// ducks it, so it can start while the app runs in the background (the app
/// has the audio background mode) and plays through AirPods when connected.
final class Speech: NSObject, AVSpeechSynthesizerDelegate {
  private let synth = AVSpeechSynthesizer()
  private var done: ((FlutterError?) -> Void)?

  override init() {
    super.init()
    synth.delegate = self
  }

  func speak(_ text: String, completion: @escaping (FlutterError?) -> Void) {
    finish(nil) // a new reply replaces one still being read
    synth.stopSpeaking(at: .immediate)
    let session = AVAudioSession.sharedInstance()
    do {
      try session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
      try session.setActive(true)
    } catch {
      completion(FlutterError(code: "audio_session", message: error.localizedDescription, details: nil))
      return
    }
    done = completion
    let utterance = AVSpeechUtterance(string: text)
    utterance.voice = AVSpeechSynthesisVoice(language: Locale.preferredLanguages.first ?? "en-US")
    utterance.rate = AVSpeechUtteranceDefaultSpeechRate
    synth.speak(utterance)
  }

  func stop() {
    synth.stopSpeaking(at: .immediate)
    finish(nil)
  }

  private func finish(_ error: FlutterError?) {
    guard let cb = done else { return }
    done = nil
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    cb(error)
  }

  func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) { finish(nil) }
  func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel u: AVSpeechUtterance) { finish(nil) }
}
