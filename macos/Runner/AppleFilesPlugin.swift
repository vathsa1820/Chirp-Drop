import AppKit
import FlutterMacOS
import Foundation
import UniformTypeIdentifiers

/// Native macOS file picking (`NSOpenPanel`) & sandbox storage directory
/// resolution over `chirpdrop/apple_files`.
final class AppleFilesPlugin: NSObject, FlutterPlugin {
  private static let channelName = "chirpdrop/apple_files"

  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: channelName,
      binaryMessenger: registrar.messenger
    )
    registrar.addMethodCallDelegate(AppleFilesPlugin(), channel: channel)
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "getStorageDirectories":
      result(resolveDirectories())
    case "pickImage":
      openPanel(imagesOnly: true, result: result)
    case "pickDocument":
      openPanel(imagesOnly: false, result: result)
    case "hasPhotoPermission":
      result(true)
    case "cleanupTempFile":
      guard let rawPath = args["path"] as? String else {
        result(false)
        return
      }
      result(cleanupTemp(path: rawPath))
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func resolveDirectories() -> [String: String] {
    let fm = FileManager.default
    let docsBase = fm.urls(for: .documentDirectory, in: .userDomainMask).first
      ?? fm.temporaryDirectory
    let supportBase = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? fm.temporaryDirectory
    let docsDir = docsBase.appendingPathComponent("ChirpDrop", isDirectory: true)
    let supportDir = supportBase.appendingPathComponent("ChirpDrop", isDirectory: true)
    try? fm.createDirectory(at: docsDir, withIntermediateDirectories: true)
    try? fm.createDirectory(at: supportDir, withIntermediateDirectories: true)
    return [
      "documentsDir": docsDir.path,
      "appSupportDir": supportDir.path,
    ]
  }

  private func openPanel(imagesOnly: Bool, result: @escaping FlutterResult) {
    DispatchQueue.main.async {
      let panel = NSOpenPanel()
      panel.canChooseFiles = true
      panel.canChooseDirectories = false
      panel.allowsMultipleSelection = false
      if imagesOnly {
        panel.allowedContentTypes = [.png, .jpeg, .webP, .gif, .image]
      }
      let response = panel.runModal()
      guard response == .OK, let url = panel.url else {
        result(nil)
        return
      }
      let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentTypeKey])
      let size = values?.fileSize ?? ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0)
      let mime = values?.contentType?.preferredMIMEType
      result([
        "path": url.path,
        "fileName": url.lastPathComponent,
        "sizeBytes": size,
        "mimeType": mime as Any,
        "isTemporary": false,
      ])
    }
  }

  private func cleanupTemp(path: String) -> Bool {
    let tempRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
      .appendingPathComponent("chirpdrop_picked", isDirectory: true).path
    guard path.hasPrefix(tempRoot) else {
      return false
    }
    do {
      if FileManager.default.fileExists(atPath: path) {
        try FileManager.default.removeItem(atPath: path)
      }
      return true
    } catch {
      return false
    }
  }
}
