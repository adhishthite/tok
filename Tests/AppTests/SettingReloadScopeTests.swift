// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import XCTest

@testable import Tok
@testable import TokEngine

@MainActor
final class SettingReloadScopeTests: XCTestCase {
  func testTheWidestScopeWins() {
    XCTAssertLessThan(SettingReloadScope.hot, .reconnectLive)
    XCTAssertLessThan(SettingReloadScope.reconnectLive, .restartEngine)
    XCTAssertEqual(DictationStore.reloadScope(for: []), .hot)
    XCTAssertEqual(DictationStore.reloadScope(for: ["SOUND_FEEDBACK"]), .hot)
    // A model picked from the catalog brings its prices along.
    XCTAssertEqual(
      DictationStore.reloadScope(for: ["GEMINI_LIVE_MODEL", "LIVE_INPUT_PRICE_PER_1M"]),
      .reconnectLive)
    XCTAssertEqual(DictationStore.reloadScope(for: ["VAD_MODE", "HOTKEY"]), .restartEngine)
    XCTAssertEqual(
      DictationStore.reloadScope(for: ["SOUND_FEEDBACK", SettingsStore.everySetting]),
      .restartEngine)
  }

  func testOnlyLiveSessionAndStreamingKeysReconnect() {
    let keys = SettingCatalog.all.filter { $0.reloadScope == .reconnectLive }.map(\.key)
    XCTAssertEqual(
      Set(keys),
      [
        "SMART_TRANSCRIPTION", "LANGUAGE_CODES", "CUSTOM_VOCABULARY", "CUSTOM_VOCABULARY_FILE",
        "GEMINI_LIVE_MODEL", "ENABLE_LIVE_WEBSOCKET", "CHUNK_MS", "SILENCE_FLUSH_MS",
        "WS_ENDPOINT_ALIGNED", "VAD_MODE", "VAD_SILENCE_MS",
      ])
    for setting in SettingCatalog.all {
      XCTAssertEqual(setting.restartsEngine, setting.reloadScope == .restartEngine, setting.key)
    }
  }

  func testDirectInsertionIsOffAndHot() throws {
    let setting = try XCTUnwrap(SettingCatalog.all.first { $0.key == "AX_INJECTION_ENABLED" })
    XCTAssertEqual(setting.reloadScope, .hot)
    XCTAssertEqual(setting.defaultValue, "false")
    XCTAssertFalse(HotSettings(EngineConfiguration()).axInjectionEnabled)
    let on = EngineConfiguration.load(values: ["AX_INJECTION_ENABLED": "true"], vocabularyText: nil)
    XCTAssertTrue(HotSettings(on).axInjectionEnabled)
  }

  func testEditsDuringATurnWaitAtTheWidestScopeRequested() async throws {
    let suite = "TokSettingReloadScopeTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString)
    let settings = SettingsStore(defaults: defaults, supportDirectory: directory)
    let store = DictationStore(settings: settings)
    // A turn in progress, so nothing is applied and no engine is ever created.
    store.engineDidEmit(.listening(lockAfter: nil))
    settings.set("SOUND_FEEDBACK", "true")
    settings.set("VAD_MODE", "auto")
    try await settled(store, at: .reconnectLive)
    XCTAssertTrue(store.settingsPending)
    settings.set("HOTKEY", "right_option")
    settings.set("LANGUAGE_CODES", "fr-FR")
    try await settled(store, at: .restartEngine)
    settings.set("VAD_MODE", "manual")
    try await Task.sleep(for: .milliseconds(600))
    XCTAssertEqual(store.pendingScope, .restartEngine, "a narrower edit cannot shrink it")
  }

  private func settled(_ store: DictationStore, at scope: SettingReloadScope) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while store.pendingScope != scope, ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(20))
    }
    XCTAssertEqual(store.pendingScope, scope)
  }
}
