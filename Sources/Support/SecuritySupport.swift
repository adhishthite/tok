// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AVFoundation
import ApplicationServices
import Security
import Synchronization

struct KeychainError: LocalizedError {
  let status: OSStatus
  var errorDescription: String? { "Keychain could not access the API key (status \(status))." }
}

/// Caches failure status only. The key remains in Keychain.
final class KeychainReadCache: Sendable {
  private struct Entry {
    var generation = 0
    var unavailable: (status: OSStatus, expires: TimeInterval)?
    mutating func invalidate() {
      generation += 1
      unavailable = nil
    }
  }
  private let cache = Mutex(Entry())
  private let now: @Sendable () -> TimeInterval
  private let read: @Sendable () -> Keychain.APIKeyState

  init(
    now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
    read: @escaping @Sendable () -> Keychain.APIKeyState
  ) {
    self.now = now
    self.read = read
  }

  func state(bypassCache: Bool = false) -> Keychain.APIKeyState {
    let time = now()
    if bypassCache { invalidateCache() }
    let snapshot = cache.withLock { $0 }
    if let failure = snapshot.unavailable, time < failure.expires {
      return .unavailable(status: failure.status)
    }
    let state = read()
    let expiration = now() + 30
    cache.withLock {
      // A read that started before an invalidation must not publish its stale answer.
      guard $0.generation == snapshot.generation else { return }
      if case .unavailable(let status) = state {
        $0.unavailable = (status, expiration)
      } else {
        $0.invalidate()
      }
    }
    return state
  }

  func invalidateCache() { cache.withLock { $0.invalidate() } }
}

enum Keychain {
  enum APIKeyState: Equatable, Sendable {
    case available(String)
    case signedOut
    case unavailable(status: OSStatus)

    /// The key, or nil when none is stored. Throws when Keychain could not answer.
    func key() throws -> String? {
      switch self {
      case .available(let key): key
      case .signedOut: nil
      case .unavailable(let status): throw KeychainError(status: status)
      }
    }
  }

  private static let readCache = KeychainReadCache { copyAPIKey() }
  static func invalidateCache() { readCache.invalidateCache() }

  static func readAPIKey() throws -> String? { try readCache.state().key() }

  private static func copyAPIKey() -> APIKeyState {
    var result: CFTypeRef?
    let status = SecItemCopyMatching(
      query(adding: [kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]), &result)
    if status == errSecItemNotFound { return .signedOut }
    guard status == errSecSuccess else { return .unavailable(status: status) }
    guard let data = result as? Data, let key = String(data: data, encoding: .utf8) else {
      return .unavailable(status: errSecDecode)
    }
    return .available(key)
  }

  static func saveAPIKey(_ value: String) throws {
    let data = Data(value.utf8)
    var status = SecItemUpdate(query(), [kSecValueData: data] as CFDictionary)
    if status == errSecItemNotFound {
      let access = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
      status = SecItemAdd(query(adding: [kSecValueData: data, kSecAttrAccessible: access]), nil)
    }
    guard status == errSecSuccess else { throw KeychainError(status: status) }
    invalidateCache()
  }

  /// Removes the key that builds 15 and earlier stored for the retired TypeSafe integration.
  static func deleteRetiredTypeSafeKey() { SecItemDelete(query("typesafe-api-key")) }

  private static func query(
    _ account: String = "gemini-api-key", adding extra: [CFString: Any] = [:]
  ) -> CFDictionary {
    let base: [CFString: Any] = [
      kSecClass: kSecClassGenericPassword, kSecAttrService: "com.adhishthite.tok",
      kSecAttrAccount: account,
    ]
    return base.merging(extra) { $1 } as CFDictionary
  }
}

struct PermissionStatus: Equatable {
  let microphone, accessibility, inputMonitoring: Bool
  var allGranted: Bool { microphone && accessibility && inputMonitoring }

  static func current() -> PermissionStatus {
    PermissionStatus(
      microphone: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
      accessibility: AXIsProcessTrusted(), inputMonitoring: CGPreflightListenEventAccess())
  }
}
