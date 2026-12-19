// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import XCTest

@testable import Tok

@MainActor
final class SettingsModelDefaultsTests: XCTestCase {
  private let versionKey = "tok.modelDefaultsMigrationVersion"

  func testMigratesAllUntouchedDefaultsBeforeLoad() {
    withDefaults([
      "GEMINI_LIVE_MODEL": "gemini-3.5-transcribe-live",
      "LIVE_INPUT_PRICE_PER_1M": "3.5",
      "LIVE_OUTPUT_PRICE_PER_1M": "21",
      "GEMINI_MODEL": "gemini-3.5-flash-lite",
      "REST_INPUT_PRICE_PER_1M": "0.3",
      "REST_OUTPUT_PRICE_PER_1M": "2.50",
      "ANALYZE_MODEL": "gemini-3.7-flash",
      "POST_PROCESS_MODEL": "gemini-3.5-flash-lite",
      "POST_PROCESS_INPUT_PRICE_PER_1M": "0.30",
      "POST_PROCESS_OUTPUT_PRICE_PER_1M": "2.50",
    ]) { defaults, directory in
      let settings = makeSettings(defaults, directory)
      XCTAssertEqual(defaults.integer(forKey: versionKey), 1)
      let expected = [
        "GEMINI_LIVE_MODEL": "gemini-transcribe-live-1",
        "LIVE_INPUT_PRICE_PER_1M": "2.50",
        "LIVE_OUTPUT_PRICE_PER_1M": "15.00",
        "GEMINI_MODEL": "gemini-transcribe-1",
        "REST_INPUT_PRICE_PER_1M": "1.25",
        "REST_OUTPUT_PRICE_PER_1M": "7.50",
        "ANALYZE_MODEL": "gemini-helium",
        "POST_PROCESS_MODEL": "gemini-helium",
        "POST_PROCESS_INPUT_PRICE_PER_1M": "1.50",
        "POST_PROCESS_OUTPUT_PRICE_PER_1M": "7.50",
      ]
      for (key, value) in expected { XCTAssertEqual(defaults.string(forKey: key), value, key) }
      settings.load()
      XCTAssertEqual(settings.values, expected)
    }
  }

  func testPreservesCustomModelsAndPricesAndLeavesMissingKeysAbsent() {
    withDefaults([
      "GEMINI_LIVE_MODEL": "gemini-custom-live",
      "LIVE_INPUT_PRICE_PER_1M": "3.50",
      "LIVE_OUTPUT_PRICE_PER_1M": "21.00",
      "GEMINI_MODEL": "gemini-3.5-flash-lite",
      "REST_INPUT_PRICE_PER_1M": "0.31",
      "REST_OUTPUT_PRICE_PER_1M": "2.50",
      "POST_PROCESS_MODEL": "gemini-3.5-flash-lite",
      "POST_PROCESS_INPUT_PRICE_PER_1M": "0.30",
    ]) { defaults, directory in
      let settings = makeSettings(defaults, directory)
      settings.load()
      XCTAssertEqual(settings.configuration.geminiLiveModel, "gemini-custom-live")
      XCTAssertEqual(settings.configuration.liveInputPricePer1M, 3.50)
      XCTAssertEqual(settings.configuration.liveOutputPricePer1M, 21.00)
      XCTAssertEqual(settings.configuration.geminiModel, "gemini-transcribe-1")
      XCTAssertEqual(defaults.string(forKey: "REST_INPUT_PRICE_PER_1M"), "0.31")
      XCTAssertEqual(defaults.string(forKey: "REST_OUTPUT_PRICE_PER_1M"), "2.50")
      XCTAssertEqual(settings.configuration.postProcessModel, "gemini-helium")
      XCTAssertEqual(defaults.string(forKey: "POST_PROCESS_INPUT_PRICE_PER_1M"), "0.30")
      XCTAssertNil(defaults.object(forKey: "POST_PROCESS_OUTPUT_PRICE_PER_1M"))
      XCTAssertEqual(settings.configuration.postProcessOutputPricePer1M, 7.50)
      XCTAssertNil(defaults.object(forKey: "ANALYZE_MODEL"))
      XCTAssertEqual(settings.configuration.analyzeModel, "gemini-helium")
    }
  }

  func testMigratesStalePricesWhenModelUsesTheShippedDefault() {
    withDefaults([
      "LIVE_INPUT_PRICE_PER_1M": "3.5",
      "LIVE_OUTPUT_PRICE_PER_1M": "21",
      "REST_INPUT_PRICE_PER_1M": "0.31",
      "REST_OUTPUT_PRICE_PER_1M": "2.50",
    ]) { defaults, directory in
      let settings = makeSettings(defaults, directory)
      settings.load()
      XCTAssertNil(defaults.object(forKey: "GEMINI_LIVE_MODEL"))
      XCTAssertEqual(settings.configuration.geminiLiveModel, "gemini-transcribe-live-1")
      XCTAssertEqual(settings.configuration.liveInputPricePer1M, 2.50)
      XCTAssertEqual(settings.configuration.liveOutputPricePer1M, 15.00)
      XCTAssertNil(defaults.object(forKey: "GEMINI_MODEL"))
      XCTAssertEqual(settings.configuration.restInputPricePer1M, 0.31)
      XCTAssertEqual(settings.configuration.restOutputPricePer1M, 2.50)
    }
  }

  func testEnvironmentOverridesRemainEffectiveAfterMigration() {
    withDefaults([
      "GEMINI_MODEL": "gemini-3.5-flash-lite",
      "REST_INPUT_PRICE_PER_1M": "0.30",
      "REST_OUTPUT_PRICE_PER_1M": "2.50",
    ]) { defaults, directory in
      let overrides = ["GEMINI_MODEL": "gemini-environment", "REST_INPUT_PRICE_PER_1M": "4.75"]
      let settings = makeSettings(defaults, directory, environment: overrides)
      settings.load()
      XCTAssertEqual(settings.overrides, overrides)
      XCTAssertEqual(settings.configuration.geminiModel, "gemini-environment")
      XCTAssertEqual(settings.configuration.restInputPricePer1M, 4.75)
      XCTAssertEqual(defaults.string(forKey: "GEMINI_MODEL"), "gemini-transcribe-1")
      XCTAssertEqual(defaults.string(forKey: "REST_INPUT_PRICE_PER_1M"), "1.25")
    }
  }

  func testMigrationDoesNotRunAgainWhenAUserEntersPreviousDefaults() {
    withDefaults([:]) { defaults, directory in
      let settings = makeSettings(defaults, directory)
      settings.set("GEMINI_LIVE_MODEL", "gemini-3.5-transcribe-live")
      settings.set("LIVE_INPUT_PRICE_PER_1M", "3.50")
      settings.set("LIVE_OUTPUT_PRICE_PER_1M", "21.00")
      let reopened = makeSettings(defaults, directory)
      reopened.load()
      XCTAssertEqual(reopened.configuration.geminiLiveModel, "gemini-3.5-transcribe-live")
      XCTAssertEqual(reopened.configuration.liveInputPricePer1M, 3.50)
      XCTAssertEqual(reopened.configuration.liveOutputPricePer1M, 21.00)
    }
  }

  func testCatalogSelectionUpdatesPricesThatMatchThePreviousModel() {
    withDefaults([versionKey: 1]) { defaults, directory in
      let settings = makeSettings(defaults, directory)
      settings.set("GEMINI_MODEL", "gemini-3.5-flash-lite")
      settings.set("REST_INPUT_PRICE_PER_1M", "0.30")
      settings.set("REST_OUTPUT_PRICE_PER_1M", "2.50")
      var reports: [Set<String>] = []
      settings.didChange = { reports.append($0) }
      settings.set("GEMINI_MODEL", "gemini-transcribe-1", syncCatalogPrices: true)
      XCTAssertEqual(settings.configuration.restInputPricePer1M, 1.25)
      XCTAssertEqual(settings.configuration.restOutputPricePer1M, 7.50)
      XCTAssertEqual(
        reports, [["GEMINI_MODEL", "REST_INPUT_PRICE_PER_1M", "REST_OUTPUT_PRICE_PER_1M"]])
    }
  }

  func testCatalogSelectionPreservesBothPricesWhenOneIsCustomOrOverridden() {
    for environment in [[:], ["LIVE_INPUT_PRICE_PER_1M": "3.50"]] {
      withDefaults([
        versionKey: 1,
        "GEMINI_LIVE_MODEL": "gemini-3.5-transcribe-live",
        "LIVE_INPUT_PRICE_PER_1M": environment.isEmpty ? "7.00" : "3.50",
        "LIVE_OUTPUT_PRICE_PER_1M": "21.00",
      ]) { defaults, directory in
        let settings = makeSettings(defaults, directory, environment: environment)
        settings.load()
        settings.set("GEMINI_LIVE_MODEL", "gemini-transcribe-live-1", syncCatalogPrices: true)
        XCTAssertEqual(settings.configuration.geminiLiveModel, "gemini-transcribe-live-1")
        XCTAssertEqual(
          settings.configuration.liveInputPricePer1M, environment.isEmpty ? 7.00 : 3.50)
        XCTAssertEqual(settings.configuration.liveOutputPricePer1M, 21.00)
      }
    }
  }

  private func makeSettings(
    _ defaults: UserDefaults, _ directory: URL, environment: [String: String] = [:]
  ) -> SettingsStore {
    SettingsStore(
      defaults: defaults, supportDirectory: directory,
      environmentValue: { environment[$0] }, readKey: { nil })
  }

  private func withDefaults(
    _ values: [String: Any], run: (UserDefaults, URL) -> Void
  ) {
    let suite = "TokSettingsModelDefaultsTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
    defer {
      defaults.removePersistentDomain(forName: suite)
      try? FileManager.default.removeItem(at: directory)
    }
    defaults.setPersistentDomain(values, forName: suite)
    run(defaults, directory)
  }
}
