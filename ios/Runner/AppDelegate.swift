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
