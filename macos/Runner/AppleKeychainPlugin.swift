import FlutterMacOS
import Foundation
import Security

/// Native macOS Keychain secret storage (`Security.framework`) isolated to
/// this device (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, zero iCloud sync).
final class AppleKeychainPlugin: NSObject, FlutterPlugin {
  private static let channelName = "chirpdrop/apple_keychain"
  private static let serviceName = "com.chirpdrop.app.keys.v2"

  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: channelName,
      binaryMessenger: registrar.messenger
    )
    registrar.addMethodCallDelegate(AppleKeychainPlugin(), channel: channel)
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "readSecret":
      guard let key = args["key"] as? String else {
        result(FlutterError(code: "INVALID_ARGS", message: "Missing key", details: nil))
        return
      }
      result(readSecret(key: key))
    case "writeSecret":
      guard let key = args["key"] as? String,
            let typed = args["value"] as? FlutterStandardTypedData else {
        result(FlutterError(code: "INVALID_ARGS", message: "Missing key or value", details: nil))
        return
      }
      let status = writeSecret(key: key, data: typed.data)
      if status == errSecSuccess {
        result(nil)
      } else {
        result(FlutterError(code: "KEYCHAIN_ERROR", message: "SecItem write failed (\(status))", details: nil))
      }
    case "deleteSecret":
      guard let key = args["key"] as? String else {
        result(FlutterError(code: "INVALID_ARGS", message: "Missing key", details: nil))
        return
      }
      deleteSecret(key: key)
      result(nil)
    case "listKeys":
      let prefix = args["prefix"] as? String ?? ""
      result(listKeys(prefix: prefix))
    case "clearAll":
      clearAll()
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func baseQuery(account: String? = nil) -> [String: Any] {
    var query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: Self.serviceName,
    ]
    if let account = account {
      query[kSecAttrAccount as String] = account
    }
    return query
  }

  private func readSecret(key: String) -> FlutterStandardTypedData? {
    var query = baseQuery(account: key)
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var out: AnyObject?
    let status = SecItemCopyMatching(query as CFDictionary, &out)
    guard status == errSecSuccess, let data = out as? Data else {
      return nil
    }
    return FlutterStandardTypedData(bytes: data)
  }

  private func writeSecret(key: String, data: Data) -> OSStatus {
    let query = baseQuery(account: key)
    let update: [String: Any] = [
      kSecValueData as String: data,
      kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
    ]
    let existingStatus = SecItemUpdate(query as CFDictionary, update as CFDictionary)
    if existingStatus != errSecItemNotFound {
      return existingStatus
    }
    var insert = query
    insert[kSecValueData as String] = data
    insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    return SecItemAdd(insert as CFDictionary, nil)
  }

  private func deleteSecret(key: String) {
    SecItemDelete(baseQuery(account: key) as CFDictionary)
  }

  private func listKeys(prefix: String) -> [String] {
    var query = baseQuery()
    query[kSecReturnAttributes as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitAll
    var out: AnyObject?
    let status = SecItemCopyMatching(query as CFDictionary, &out)
    guard status == errSecSuccess, let items = out as? [[String: Any]] else {
      return []
    }
    return items
      .compactMap { $0[kSecAttrAccount as String] as? String }
      .filter { $0.hasPrefix(prefix) }
      .sorted()
  }

  private func clearAll() {
    SecItemDelete(baseQuery() as CFDictionary)
  }
}
