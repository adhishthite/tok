// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import XCTest

@testable import TokEngine

final class ModelCapabilitiesTests: XCTestCase {
  func testDedicatedTranscriptionModelsRejectTextOperations() {
    for id in [
      "gemini-transcribe-live-1", "gemini-3.5-transcribe-live",
      "gemini-transcribe-1", "gemini-3.5-transcribe",
    ] {
      XCTAssertTrue(ModelCapabilities.isDedicatedSTT(id))
      XCTAssertFalse(ModelCapabilities.supportsCacheControl(id))
      XCTAssertFalse(ModelCapabilities.allowsCleanupAndAnalysis(id))
      XCTAssertTrue(ModelCapabilities.supportedThinkingLevels(id).isEmpty)
    }
    XCTAssertFalse(ModelCapabilities.isDedicatedSTT("gemini-transcribe-fixture"))
  }

  func testThinkingAndTokenLimitsByModel() {
    let cases: [(String, [String], Bool)] = [
      ("gemini-helium", ["MINIMAL", "LOW", "MEDIUM", "HIGH", "XHIGH"], true),
      ("gemini-4-hydrogen", ["LOW", "MEDIUM", "HIGH", "XHIGH"], true),
      ("gemini-4-neon", ["LOW", "MEDIUM", "HIGH", "XHIGH"], true),
      ("gemini-4-carbon", ["LOW", "MEDIUM", "HIGH"], true),
      ("gemini-3.5-flash-lite", ["MINIMAL", "LOW", "MEDIUM", "HIGH"], false),
    ]
    for (id, levels, isGemini4) in cases {
      XCTAssertEqual(ModelCapabilities.isGemini4Family(id), isGemini4)
      XCTAssertEqual(ModelCapabilities.supportsCacheControl(id), isGemini4)
      XCTAssertEqual(ModelCapabilities.supportedThinkingLevels(id), levels)
      XCTAssertEqual(ModelCapabilities.defaultCleanupThinkingLevel(id), levels.first)
      XCTAssertEqual(ModelCapabilities.defaultAnalyzeThinkingLevel(id), "LOW")
      XCTAssertEqual(ModelCapabilities.recommendedMaxOutputTokens(id), isGemini4 ? 32768 : 8192)
      XCTAssertTrue(ModelCapabilities.allowsCleanupAndAnalysis(id))
    }
    XCTAssertNil(ModelCapabilities.defaultAnalyzeThinkingLevel("gemini-3.7-flash"))
    XCTAssertNil(ModelCapabilities.defaultCleanupThinkingLevel("gemini-3.7-flash"))
  }

  func testCatalogPricesAndSlots() {
    let expected: [(String, ModelCatalog.Slot, Double, Double)] = [
      ("gemini-transcribe-live-1", .transcribeLive, 2.5, 15),
      ("gemini-transcribe-1", .transcribeRest, 1.25, 7.5),
      ("gemini-helium", .generalRest, 1.5, 7.5),
      ("gemini-4-hydrogen", .generalRest, 1.5, 7.5),
      ("gemini-3.5-transcribe-live", .transcribeLive, 3.5, 21),
      ("gemini-3.5-flash-lite", .generalRest, 0.30, 2.5),
      ("gemini-3.8-flash", .generalRest, 1.5, 7.5),
    ]
    let entries = Dictionary(uniqueKeysWithValues: ModelCatalog.entries.map { ($0.id, $0) })
    for (id, slot, input, output) in expected {
      XCTAssertEqual(entries[id]?.slot, slot)
      XCTAssertEqual(entries[id]?.inputUSDPerMillion, input)
      XCTAssertEqual(entries[id]?.outputUSDPerMillion, output)
    }
    XCTAssertEqual(ModelCatalog.models(for: .transcribeLive), ["gemini-transcribe-live-1"])
    XCTAssertEqual(ModelCatalog.models(for: .transcribeRest), ["gemini-transcribe-1"])
    XCTAssertEqual(ModelCatalog.models(for: .generalRest), ["gemini-helium", "gemini-4-hydrogen"])
    XCTAssertEqual(
      ModelCatalog.prices(for: "gemini-3.5-flash-lite", in: .transcribeRest)?.inputUSDPerMillion,
      0.30)
    XCTAssertNil(ModelCatalog.prices(for: "gemini-transcribe-live-1", in: .generalRest))
    XCTAssertNil(ModelCatalog.prices(for: "gemini-custom", in: .generalRest))
  }

  func testShippedModelAndPriceDefaults() {
    for config in [
      EngineConfiguration(), EngineConfiguration.load(values: [:], vocabularyText: ""),
    ] {
      XCTAssertEqual(config.geminiLiveModel, "gemini-transcribe-live-1")
      XCTAssertEqual(config.geminiModel, "gemini-transcribe-1")
      XCTAssertEqual(config.analyzeModel, "gemini-helium")
      XCTAssertEqual(config.postProcessModel, "gemini-helium")
      XCTAssertEqual(config.liveInputPricePer1M, 2.50)
      XCTAssertEqual(config.liveOutputPricePer1M, 15.00)
      XCTAssertEqual(config.restInputPricePer1M, 1.25)
      XCTAssertEqual(config.restOutputPricePer1M, 7.50)
      XCTAssertEqual(config.postProcessInputPricePer1M, 1.50)
      XCTAssertEqual(config.postProcessOutputPricePer1M, 7.50)
      XCTAssertEqual(config.vadMode, "manual")
    }
    XCTAssertEqual(EngineConfiguration.load(values: ["VAD_MODE": "hybrid"]).vadMode, "hybrid")
  }
}
