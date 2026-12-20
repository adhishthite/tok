// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation
import XCTest

@testable import TokEngine

final class ServiceProbeTests: XCTestCase {
  func testEmptyKeyFailsBeforeAnyRequest() async {
    var configuration = EngineConfiguration()
    configuration.geminiApiKey = ""
    do {
      try await ServiceProbe.validate(configuration: configuration)
      XCTFail("An empty key must not validate.")
    } catch {
      XCTAssertEqual((error as NSError).code, 1)
      XCTAssertEqual(error.localizedDescription, "Enter an API key first.")
    }
  }

  func testStatusMessagesSeparateKeyProblemsFromServiceProblems() {
    XCTAssertNil(ServiceProbe.message(forStatus: 200))
    for status in [400, 403] {
      XCTAssertEqual(
        ServiceProbe.message(forStatus: status),
        "The API key was rejected. Check the key and try again.")
    }
    XCTAssertEqual(
      ServiceProbe.message(forStatus: 401),
      "The API key was rejected. New keys can take up to a minute to activate; wait a minute and try again."
    )
    XCTAssertEqual(ServiceProbe.message(forStatus: 429), "Rate limited. Try again in a minute.")
    XCTAssertEqual(ServiceProbe.message(forStatus: 503), "Gemini is unavailable right now.")
    XCTAssertEqual(
      ServiceProbe.message(forStatus: 302), "Gemini could not verify the key. Try again.")
  }

  func testTransportFailuresNeverAccuseTheKey() {
    XCTAssertEqual(
      ServiceProbe.message(for: URLError(.notConnectedToInternet)), "No network connection.")
    XCTAssertEqual(
      ServiceProbe.message(for: URLError(.cannotFindHost)), "No network connection.")
    XCTAssertEqual(
      ServiceProbe.message(for: URLError(.timedOut)), "Gemini did not respond in time. Try again.")
  }

  func testProbeUsesTheLightweightModelsEndpoint() {
    // The probe must stay on the REST endpoint the engine already warms, not a live session.
    XCTAssertEqual(
      ServiceProbe.probeURLString,
      "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1")
    XCTAssertEqual(ServiceProbe.timeoutSeconds, 10)
  }

  func testConfiguredModelsAreProbedByName() {
    XCTAssertEqual(
      ServiceProbe.modelURL(for: "gemini-transcribe-live-1")?.absoluteString,
      "https://generativelanguage.googleapis.com/v1beta/models/gemini-transcribe-live-1")
    // A resource-prefixed name would pass here and fail at runtime, so it is refused, as
    // is anything that could change the path or add a query.
    XCTAssertNil(ServiceProbe.modelURL(for: "models/gemini-transcribe-1"))
    XCTAssertNil(ServiceProbe.modelURL(for: "gemini/../models"))
    XCTAssertNil(ServiceProbe.modelURL(for: ""))
  }

  func testOnlyDictationAndEnabledCleanupGateKeySetup() {
    var configuration = EngineConfiguration()
    configuration.geminiLiveModel = "live-model"
    configuration.geminiModel = "rest-model"
    configuration.enableLiveWebSocket = true
    configuration.postProcessModel = "cleanup-model"
    configuration.analyzeModel = "analysis-model"
    XCTAssertEqual(
      ServiceProbe.modelsToProbe(configuration), ["live-model", "rest-model"])
    configuration.postProcessEnabled = true
    XCTAssertEqual(
      ServiceProbe.modelsToProbe(configuration),
      ["live-model", "rest-model", "cleanup-model"])
    configuration.enableLiveWebSocket = false
    XCTAssertEqual(
      ServiceProbe.modelsToProbe(configuration), ["rest-model", "cleanup-model"])
  }

  func testKeySetupDoesNotRequireAccessToTheAnalyzer() async throws {
    var configuration = EngineConfiguration()
    configuration.geminiApiKey = "fixture"
    configuration.postProcessEnabled = false
    configuration.enableLiveWebSocket = true
    configuration.analyzeModel = "analysis-only"
    var requested: [String] = []
    try await ServiceProbe.validate(configuration: configuration) { url, _ in
      requested.append(url.lastPathComponent)
      return url.lastPathComponent == "analysis-only" ? 403 : 200
    }
    XCTAssertEqual(requested, ["models", configuration.geminiLiveModel, configuration.geminiModel])
  }

  func testProbesSkipEmptyModelsAndKeepFirstOccurrence() {
    var configuration = EngineConfiguration()
    configuration.enableLiveWebSocket = true
    configuration.postProcessEnabled = true
    XCTAssertEqual(
      ServiceProbe.modelsToProbe(configuration),
      ["gemini-transcribe-live-1", "gemini-transcribe-1", "gemini-helium"])
    configuration.analyzeModel = ""
    configuration.geminiLiveModel = ""
    configuration.postProcessModel = configuration.geminiModel
    XCTAssertEqual(
      ServiceProbe.modelsToProbe(configuration), ["gemini-transcribe-1"])
  }

  func testModelProbeStatusMapsHTTPResponses() {
    for status in [200, 204] {
      XCTAssertEqual(ModelProbeStatus(httpStatus: status), .available)
    }
    for status in [403, 404] {
      XCTAssertEqual(ModelProbeStatus(httpStatus: status), .unavailable(httpStatus: status))
    }
    for status in [302, 400, 401, 429, 503] {
      XCTAssertEqual(ModelProbeStatus(httpStatus: status), .requestFailed(httpStatus: status))
    }
  }

  func testModelProbeRejectsInvalidInputBeforeAnyRequest() async throws {
    let noKey = try await ServiceProbe.modelStatus(for: "gemini-helium", apiKey: "")
    XCTAssertEqual(noKey, .missingAPIKey)
    let invalid = try await ServiceProbe.modelStatus(for: "models/gemini-helium", apiKey: "fixture")
    XCTAssertEqual(invalid, .invalidModelID)
  }
}
