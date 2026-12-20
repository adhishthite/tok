// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

public enum ModelCatalog {
  public enum Slot: Sendable {
    case transcribeLive
    case transcribeRest
    case generalRest
  }
  public struct Entry: Sendable {
    public let id: String
    public let slot: Slot
    public let inputUSDPerMillion, outputUSDPerMillion: Double
    fileprivate init(_ id: String, _ slot: Slot, input: Double, output: Double) {
      (self.id, self.slot) = (id, slot)
      (inputUSDPerMillion, outputUSDPerMillion) = (input, output)
    }
  }
  public static let defaultAnalyzeModel = "gemini-helium"
  public static let defaultCleanupModel = defaultAnalyzeModel
  public static let recommendedLiveModel = "gemini-transcribe-live-1"
  public static let defaultLiveModel = recommendedLiveModel
  public static let recommendedRESTModel = "gemini-transcribe-1"
  private static let currentEntries: [Entry] = [
    Entry(recommendedLiveModel, .transcribeLive, input: 2.50, output: 15.00),
    Entry(recommendedRESTModel, .transcribeRest, input: 1.25, output: 7.50),
    Entry(defaultAnalyzeModel, .generalRest, input: 1.50, output: 7.50),
    Entry("gemini-4-hydrogen", .generalRest, input: 1.50, output: 7.50),
  ]
  // Legacy rates remain available for explicitly entered model IDs.
  public static let entries: [Entry] =
    currentEntries + [
      Entry("gemini-3.5-transcribe-live", .transcribeLive, input: 3.50, output: 21.00),
      Entry("gemini-3.5-flash-lite", .generalRest, input: 0.30, output: 2.50),
      Entry("gemini-3.8-flash", .generalRest, input: 1.50, output: 7.50),
    ]
  public static func models(for slot: Slot) -> [String] {
    currentEntries.filter { $0.slot == slot }.map(\.id)
  }
  public static func prices(for model: String, in slot: Slot) -> Entry? {
    entries.first {
      $0.id == model && ($0.slot == slot || (slot == .transcribeRest && $0.slot == .generalRest))
    }
  }
  public static func slot(forSetting key: String) -> Slot? {
    switch key {
    case "GEMINI_LIVE_MODEL": .transcribeLive
    case "GEMINI_MODEL": .transcribeRest
    case "ANALYZE_MODEL", "POST_PROCESS_MODEL": .generalRest
    default: nil
    }
  }
}

public enum ModelCapabilities {
  public static func isDedicatedSTT(_ model: String) -> Bool {
    model.lowercased().contains("transcribe")
  }
  public static func isGemini4Family(_ model: String) -> Bool {
    switch model {
    case "gemini-helium", "gemini-4-hydrogen", "gemini-4-neon", "gemini-4-carbon": true
    default: false
    }
  }
  public static func supportsCacheControl(_ model: String) -> Bool { isGemini4Family(model) }
  public static func supportedThinkingLevels(_ model: String) -> [String] {
    switch model {
    case "gemini-helium": ["MINIMAL", "LOW", "MEDIUM", "HIGH", "XHIGH"]
    case "gemini-4-hydrogen", "gemini-4-neon": ["LOW", "MEDIUM", "HIGH", "XHIGH"]
    case "gemini-4-carbon": ["LOW", "MEDIUM", "HIGH"]
    case "gemini-3.5-flash-lite": ["MINIMAL", "LOW", "MEDIUM", "HIGH"]
    default: []
    }
  }
  public static func defaultCleanupThinkingLevel(_ model: String) -> String? {
    supportedThinkingLevels(model).first
  }
  public static func defaultAnalyzeThinkingLevel(_ model: String) -> String? {
    supportedThinkingLevels(model).contains("LOW") ? "LOW" : nil
  }
  public static func recommendedMaxOutputTokens(_ model: String) -> Int {
    isGemini4Family(model) ? 32_768 : 8192
  }
  public static func allowsCleanupAndAnalysis(_ model: String) -> Bool { !isDedicatedSTT(model) }
}

public enum ModelProbeStatus: Equatable, Sendable {
  case available
  case unavailable(httpStatus: Int)
  case invalidModelID
  case missingAPIKey
  case requestFailed(httpStatus: Int)
  init(httpStatus: Int) {
    switch httpStatus {
    case 200...299: self = .available
    case 403, 404: self = .unavailable(httpStatus: httpStatus)
    default: self = .requestFailed(httpStatus: httpStatus)
    }
  }
}

public enum ServiceProbe {
  static let probeURLString = GeminiEndpoint.modelListURL.absoluteString
  static let timeoutSeconds = 10.0
  static func modelURL(for model: String) -> URL? { GeminiEndpoint.modelURL(for: model) }
  public static func validate(configuration: EngineConfiguration) async throws {
    try await validate(configuration: configuration, requestStatus: status)
  }
  static func validate(
    configuration: EngineConfiguration, requestStatus: (URL, String) async throws -> Int
  ) async throws {
    let key = configuration.geminiApiKey
    guard !key.isEmpty else { throw failure(code: 1, message: "Enter an API key first.") }
    let keyStatus = try await requestStatus(GeminiEndpoint.modelListURL, key)
    if let problem = message(forStatus: keyStatus) {
      throw failure(code: keyStatus, message: problem)
    }
    // On-demand analysis validates its own model when the user requests it.
    for model in modelsToProbe(configuration) {
      switch try await modelStatus(for: model, apiKey: key, requestStatus: requestStatus) {
      case .available: break
      case .invalidModelID:
        throw failure(code: 5, message: "The model name \"\(model)\" is not valid.")
      case .missingAPIKey: throw failure(code: 1, message: "Enter an API key first.")
      case .unavailable(let status):
        throw failure(
          code: status, message: "The model \"\(model)\" is not available for this key.")
      case .requestFailed(let status):
        throw failure(
          code: status, message: message(forStatus: status) ?? "Gemini is unavailable right now.")
      }
    }
  }
  /// Checks model availability through metadata only. Transport and cancellation errors throw.
  public static func modelStatus(for model: String, apiKey: String) async throws -> ModelProbeStatus
  {
    try await modelStatus(for: model, apiKey: apiKey, requestStatus: status)
  }
  private static func modelStatus(
    for model: String, apiKey: String, requestStatus: (URL, String) async throws -> Int
  ) async throws -> ModelProbeStatus {
    guard !apiKey.isEmpty else { return .missingAPIKey }
    guard let url = modelURL(for: model) else { return .invalidModelID }
    return ModelProbeStatus(httpStatus: try await requestStatus(url, apiKey))
  }
  static func modelsToProbe(_ configuration: EngineConfiguration) -> [String] {
    var models: [String] = []
    if configuration.enableLiveWebSocket { models.append(configuration.geminiLiveModel) }
    models.append(configuration.geminiModel)
    if configuration.postProcessEnabled { models.append(configuration.postProcessModel) }
    var seen: Set<String> = []
    return models.filter { !$0.isEmpty && seen.insert($0).inserted }
  }
  private static func status(of url: URL, apiKey: String) async throws -> Int {
    // Ignore caches so a 200 from an earlier key never validates a different one.
    let request = GeminiHTTPClient.makeRequest(
      url: url, method: "GET", apiKey: apiKey, timeout: timeoutSeconds,
      cachePolicy: .reloadIgnoringLocalAndRemoteCacheData)
    let response: URLResponse
    do { (_, response) = try await GeminiHTTPClient.sharedSession.data(for: request) } catch let
      error as URLError
    {
      try Task.checkCancellation()
      throw failure(code: 3, message: message(for: error))
    }
    try Task.checkCancellation()
    guard let http = response as? HTTPURLResponse else {
      throw failure(code: 4, message: "Gemini is unavailable right now.")
    }
    return http.statusCode
  }
  /// nil means the key works.
  static func message(forStatus status: Int) -> String? {
    switch status {
    case 200...299: nil
    case 401:
      "The API key was rejected. New keys can take up to a minute to activate; wait a minute and try again."
    case 400, 403: "The API key was rejected. Check the key and try again."
    case 429: "Rate limited. Try again in a minute."
    case 500...599: "Gemini is unavailable right now."
    default: "Gemini could not verify the key. Try again."
    }
  }
  static func message(for error: URLError) -> String {
    error.code == .timedOut
      ? "Gemini did not respond in time. Try again." : "No network connection."
  }
  private static func failure(code: Int, message: String) -> NSError {
    NSError(domain: "Tok.Setup", code: code, userInfo: [NSLocalizedDescriptionKey: message])
  }
}
