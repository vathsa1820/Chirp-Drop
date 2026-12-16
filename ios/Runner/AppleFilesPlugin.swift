import Flutter
import Foundation
import Photos
import PhotosUI
import UIKit
import UniformTypeIdentifiers

/// Native iOS file picking (`PHPickerViewController` / `UIDocumentPickerViewController`)
/// preserving raw unmodified file bytes and staging into sandbox cache.
final class AppleFilesPlugin: NSObject, FlutterPlugin, PHPickerViewControllerDelegate, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
  private static let channelName = "chirpdrop/apple_files"
  private var pendingResult: FlutterResult?

  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: channelName,
      binaryMessenger: registrar.messenger()
    )
    registrar.addMethodCallDelegate(AppleFilesPlugin(), channel: channel)
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "getStorageDirectories":
      result(resolveDirectories())
    case "pickImage":
      presentImagePicker(result: result)
    case "pickDocument":
      presentDocumentPicker(result: result)
    case "hasPhotoPermission":
      let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
      // PHPickerViewController runs out-of-process with per-selection user consent and works unless restricted.
      result(status != .restricted)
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

  private func topViewController() -> UIViewController? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let root = scenes.flatMap(\.windows).first(where: \.isKeyWindow)?.rootViewController
    var current = root
    while let presented = current?.presentedViewController {
      current = presented
    }
    return current
  }

  private func presentImagePicker(result: @escaping FlutterResult) {
    DispatchQueue.main.async {
      guard self.pendingResult == nil, let presenter = self.topViewController() else {
        result(nil)
        return
      }
      var config = PHPickerConfiguration(photoLibrary: .shared())
      config.selectionLimit = 1
      config.filter = .images
      config.preferredAssetRepresentationMode = .current
      let picker = PHPickerViewController(configuration: config)
      picker.delegate = self
      picker.presentationController?.delegate = self
      self.pendingResult = result
      presenter.present(picker, animated: true)
    }
  }

  private func presentDocumentPicker(result: @escaping FlutterResult) {
    DispatchQueue.main.async {
      guard self.pendingResult == nil, let presenter = self.topViewController() else {
        result(nil)
        return
      }
      let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
      picker.delegate = self
      picker.presentationController?.delegate = self
      picker.allowsMultipleSelection = false
      self.pendingResult = result
      presenter.present(picker, animated: true)
    }
  }

  private func stagingDirectory() -> URL {
    let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
      .appendingPathComponent("chirpdrop_picked", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
    picker.dismiss(animated: true)
    guard let callback = pendingResult else { return }
    pendingResult = nil
    guard let item = results.first?.itemProvider else {
      callback(nil)
      return
    }
    let preferredImageTypes = [
      UTType.png.identifier,
      UTType.jpeg.identifier,
      UTType.webP.identifier,
      UTType.gif.identifier,
      UTType.heic.identifier,
      UTType.image.identifier,
    ]
    let typeId = preferredImageTypes.first(where: { item.hasItemConformingToTypeIdentifier($0) })
      ?? item.registeredTypeIdentifiers.first
      ?? UTType.image.identifier
    item.loadFileRepresentation(forTypeIdentifier: typeId) { [weak self] url, _ in
      guard let self = self, let srcUrl = url else {
        DispatchQueue.main.async { callback(nil) }
        return
      }
      let fileName = srcUrl.lastPathComponent
      let dest = self.stagingDirectory()
        .appendingPathComponent("\(UUID().uuidString)_\(fileName)")
      do {
        try FileManager.default.copyItem(at: srcUrl, to: dest)
        let values = try? dest.resourceValues(forKeys: [.fileSizeKey, .contentTypeKey])
        let size = values?.fileSize ?? ((try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? Int) ?? 0)
        var payload: [String: Any] = [
          "path": dest.path,
          "fileName": fileName,
          "sizeBytes": size,
          "isTemporary": true,
        ]
        if let mime = values?.contentType?.preferredMIMEType {
          payload["mimeType"] = mime
        }
        DispatchQueue.main.async {
          callback(payload)
        }
      } catch {
        DispatchQueue.main.async { callback(nil) }
      }
    }
  }

  func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
    pendingResult?(nil)
    pendingResult = nil
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    pendingResult?(nil)
    pendingResult = nil
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    guard let callback = pendingResult else { return }
    pendingResult = nil
    guard let srcUrl = urls.first else {
      callback(nil)
      return
    }
    let scoped = srcUrl.startAccessingSecurityScopedResource()
    defer {
      if scoped {
        srcUrl.stopAccessingSecurityScopedResource()
      }
    }
    let fileName = srcUrl.lastPathComponent.isEmpty ? "file.bin" : srcUrl.lastPathComponent
    let dest = stagingDirectory().appendingPathComponent("\(UUID().uuidString)_\(fileName)")
    do {
      if srcUrl.path != dest.path {
        try FileManager.default.copyItem(at: srcUrl, to: dest)
      }
      let values = try? dest.resourceValues(forKeys: [.fileSizeKey, .contentTypeKey])
      let size = values?.fileSize ?? ((try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? Int) ?? 0)
      var payload: [String: Any] = [
        "path": dest.path,
        "fileName": fileName,
        "sizeBytes": size,
        "isTemporary": true,
      ]
      if let mime = values?.contentType?.preferredMIMEType {
        payload["mimeType"] = mime
      }
      callback(payload)
    } catch {
      callback(nil)
    }
  }

  private func cleanupTemp(path: String) -> Bool {
    let tempRoot = stagingDirectory().path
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
