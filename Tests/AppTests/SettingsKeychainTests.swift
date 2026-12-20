// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Security
import XCTest
import os

@testable import Tok
@testable import TokEngine

/// A Keychain error reading the Gemini key sets `loadError`; a successful read clears it.
/// See `SettingsStore.load()`.
@MainActor
final class SettingsKeychainTests: XCTestCase {
  private func makeSettings(readKey: @escaping () throws -> String?) -> (
    SettingsStore, String, URL
  ) {
    let suite = "TokSettingsKeychainTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString)
    return (
      SettingsStore(defaults: defaults, supportDirectory: directory, readKey: readKey),
      suite,
      directory
    )
  }

  func testGeminiReadFailureSetsLoadError() {
    let (settings, suite, directory) = makeSettings {
      throw KeychainError(status: errSecInteractionNotAllowed)
    }
    defer {
      UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
      try? FileManager.default.removeItem(at: directory)
    }
    settings.load()
    XCTAssertNotNil(settings.loadError)
    XCTAssertFalse(settings.hasAPIKey)
  }

  func testGeminiReadSucceedsWithNoError() {
    let (settings, suite, directory) = makeSettings { "gemini-key" }
    defer {
      UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
      try? FileManager.default.removeItem(at: directory)
    }
    settings.load()
    XCTAssertNil(settings.loadError)
    XCTAssertTrue(settings.hasAPIKey)
    XCTAssertEqual(settings.configuration.geminiApiKey, "gemini-key")
  }

  func testRetryKeychainBypassesTheRememberedFailure() {
    let state = OSAllocatedUnfairLock(
      initialState: Keychain.APIKeyState.unavailable(status: errSecInteractionNotAllowed))
    let reads = OSAllocatedUnfairLock(initialState: 0)
    // The clock never moves, so only a bypass can end the 30 second memory of the failure.
    let cache = KeychainReadCache(
      now: { 100 },
      read: {
        reads.withLock { $0 += 1 }
        return state.withLock { $0 }
      })
    let suite = "TokSettingsKeychainTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString)
    defer {
      defaults.removePersistentDomain(forName: suite)
      try? FileManager.default.removeItem(at: directory)
    }
    defaults.set("right_option", forKey: "HOTKEY")
    let settings = SettingsStore(
      defaults: defaults, supportDirectory: directory, environmentValue: { _ in nil },
      readKey: { try cache.state().key() }, invalidateKeyCache: cache.invalidateCache)
    var changes: [Set<String>] = []
    settings.didChange = { changes.append($0) }

    settings.load()
    XCTAssertEqual(settings.keychainError?.status, errSecInteractionNotAllowed)
    XCTAssertFalse(settings.retryKeychain(), "a keychain that is still locked stays an error")
    XCTAssertEqual(reads.withLock { $0 }, 2)
    XCTAssertNotNil(settings.keychainError)
    XCTAssertTrue(changes.isEmpty)

    state.withLock { $0 = .available("fixture-key") }
    settings.load()
    XCTAssertNotNil(settings.keychainError, "an ordinary load still trusts the remembered failure")
    XCTAssertEqual(reads.withLock { $0 }, 2)

    XCTAssertTrue(settings.retryKeychain())
    XCTAssertEqual(reads.withLock { $0 }, 3)
    XCTAssertNil(settings.keychainError)
    XCTAssertNil(settings.loadError)
    XCTAssertTrue(settings.hasAPIKey)
    XCTAssertEqual(settings.string("HOTKEY"), "right_option", "stored settings load with the key")
    XCTAssertEqual(changes, [[SettingsStore.everySetting]])
  }

  func testAMissingKeyIsNotAKeychainError() {
    let (settings, suite, directory) = makeSettings { nil }
    defer {
      UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
      try? FileManager.default.removeItem(at: directory)
    }
    settings.load()
    XCTAssertNil(settings.keychainError)
    XCTAssertNil(settings.loadError)
  }
}
