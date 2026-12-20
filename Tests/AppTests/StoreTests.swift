// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Sparkle
import XCTest

@testable import Tok
@testable import TokEngine

@MainActor
final class StoreTests: XCTestCase {
  func testSettingsChangesRetainBundleBuildIdentity() {
    let suite = "TokBuildIdentityTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = SettingsStore(
      defaults: defaults,
      supportDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(
        UUID().uuidString))
    settings.set("HOTKEY", "fn")
    XCTAssertEqual(settings.configuration.buildId, BuildIdentity.revision)
    XCTAssertFalse(settings.configuration.buildId.isEmpty)
    settings.set("BUILD_ID", "untrusted-import-value")
    XCTAssertEqual(settings.configuration.buildId, BuildIdentity.revision)
  }

  func testStateTracksEngineEventsWithoutStartingHardware() {
    let store = DictationStore()
    store.engineDidEmit(.ready)
    XCTAssertEqual(store.status, .ready)
    store.engineDidEmit(.listening(lockAfter: 15))
    XCTAssertEqual(store.status, .listening)
    store.engineDidEmit(.locked)
    XCTAssertEqual(store.status, .locked)
    store.engineDidEmit(.processing)
    XCTAssertEqual(store.status, .processing)
    store.engineDidEmit(.microphoneReleased)
    XCTAssertEqual(store.status, .microphoneReleased)
    store.engineDidEmit(.failure("Test failure"))
    XCTAssertEqual(store.message, "Test failure")
  }

  func testDiagnosticsRemainBounded() {
    let store = DictationStore()
    for index in 0..<350 { store.engineDidEmit(.diagnostic("Test line \(index)")) }
    XCTAssertEqual(store.diagnostics.count, 300)
    XCTAssertEqual(store.diagnostics.first?.message, "Test line 50")
    XCTAssertEqual(store.diagnostics.last?.message, "Test line 349")
  }

  func testImporterPreservesQuotedValuesAndEmptySettings() {
    let parsed = EnvImporter.parse(
      """
      # Comment
      HOTKEY=FN
      CUSTOM_VOCABULARY="a=b, c#d"
      INPUT_DEVICE=
      LANGUAGE_CODES='en-IN,mr-IN'
      """)
    XCTAssertEqual(parsed["HOTKEY"], "FN")
    XCTAssertEqual(parsed["CUSTOM_VOCABULARY"], "a=b, c#d")
    XCTAssertEqual(parsed["INPUT_DEVICE"], "")
    XCTAssertEqual(parsed["LANGUAGE_CODES"], "en-IN,mr-IN")
  }

  func testUpdateDelegatePinsPostponementSelectorAndInvokesOnce() {
    let delegate = UpdateDelegate()
    let selector = NSSelectorFromString(
      "updater:shouldPostponeRelaunchForUpdate:untilInvokingBlock:")
    XCTAssertTrue(delegate.responds(to: selector))

    var active = false
    delegate.isDictationActive = { active }
    let driver = SPUStandardUserDriver(hostBundle: .main, delegate: nil)
    let updater = SPUUpdater(
      hostBundle: .main, applicationBundle: .main, userDriver: driver, delegate: delegate)
    let item = SUAppcastItem.empty()

    var calls = 0
    XCTAssertFalse(
      delegate.updater(updater, shouldPostponeRelaunchForUpdate: item) { calls += 1 })
    XCTAssertEqual(calls, 0)

    active = true
    XCTAssertTrue(
      delegate.updater(updater, shouldPostponeRelaunchForUpdate: item) { calls += 1 })
    XCTAssertEqual(calls, 0)

    delegate.dictationEnded()
    XCTAssertEqual(calls, 1)
    delegate.dictationEnded()
    XCTAssertEqual(calls, 1)
  }

  func testPostponedUpdateRunsOnceOnPauseAndPermissionLoss() throws {
    let suite = "TokPostponeTests.\(UUID().uuidString)"
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let defaults = UserDefaults(suiteName: suite)!
    defer {
      defaults.removePersistentDomain(forName: suite)
      try? FileManager.default.removeItem(at: directory)
    }
    var granted = true
    let settings = SettingsStore(
      defaults: defaults, supportDirectory: directory, readKey: { nil }, invalidateKeyCache: {})
    let health = PermissionHealthStore(confirmationDelay: .zero, minimumInterval: 60) { .healthy }
    let store = DictationStore(
      settings: settings, permissionHealth: health,
      currentPermissions: {
        PermissionStatus(microphone: granted, accessibility: granted, inputMonitoring: granted)
      })
    store.updates.isDictationActive = { [weak store] in store?.dictationActive ?? false }
    let delegate = try XCTUnwrap(
      Mirror(reflecting: store.updates).children.compactMap { $0.value as? UpdateDelegate }.first)
    let driver = SPUStandardUserDriver(hostBundle: .main, delegate: nil)
    let updater = SPUUpdater(
      hostBundle: .main, applicationBundle: .main, userDriver: driver, delegate: delegate)
    let item = SUAppcastItem.empty()

    var pauseCalls = 0
    store.engineDidEmit(.listening(lockAfter: 15))
    XCTAssertTrue(
      delegate.updater(updater, shouldPostponeRelaunchForUpdate: item) { pauseCalls += 1 })
    XCTAssertEqual(pauseCalls, 0)
    store.setPaused(true)
    XCTAssertEqual(store.status, .paused)
    XCTAssertEqual(pauseCalls, 1)
    store.setPaused(true)
    store.updates.dictationEnded()
    XCTAssertEqual(pauseCalls, 1)

    var permissionCalls = 0
    store.engineDidEmit(.listening(lockAfter: 15))
    XCTAssertTrue(
      delegate.updater(updater, shouldPostponeRelaunchForUpdate: item) { permissionCalls += 1 })
    XCTAssertEqual(permissionCalls, 0)
    granted = false
    store.refreshPermissions()
    XCTAssertEqual(store.status, .setup)
    XCTAssertEqual(permissionCalls, 1)
    store.updates.dictationEnded()
    XCTAssertEqual(permissionCalls, 1)
  }
}
