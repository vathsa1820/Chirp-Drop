import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    _ = chirpdrop_ggwave_symbol_table
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let audioReg = engineBridge.pluginRegistry.registrar(forPlugin: "AppleAudioPlugin") {
      AppleAudioPlugin.register(with: audioReg)
    }
    if let keychainReg = engineBridge.pluginRegistry.registrar(forPlugin: "AppleKeychainPlugin") {
      AppleKeychainPlugin.register(with: keychainReg)
    }
    if let filesReg = engineBridge.pluginRegistry.registrar(forPlugin: "AppleFilesPlugin") {
      AppleFilesPlugin.register(with: filesReg)
    }
  }
}
