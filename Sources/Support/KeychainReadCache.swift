// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation
import Security
import Synchronization

/// Caches failure status only. The key remains in Keychain.
final class KeychainReadCache: Sendable {
  private typealias Failure = (status: OSStatus, expires: TimeInterval)
  private let cache = Mutex<(generation: Int, unavailable: Failure?)>((0, nil))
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
    let snapshot = cache.withLock {
      if bypassCache {
        $0.generation += 1
        $0.unavailable = nil
      }
      return $0
    }
    if let failure = snapshot.unavailable, time < failure.expires {
      return .unavailable(status: failure.status)
    }
    let state = read()
    let expiration = now() + 30
    cache.withLock {
      guard $0.generation == snapshot.generation else { return }
      if case .unavailable(let status) = state {
        $0.unavailable = (status, expiration)
      } else {
        $0.generation += 1
        $0.unavailable = nil
      }
    }
    return state
  }

  func invalidateCache() {
    cache.withLock {
      $0.generation += 1
      $0.unavailable = nil
    }
  }
}
