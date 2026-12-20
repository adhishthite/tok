// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

public enum ServiceProbe {
  /// The lightest authenticated call the service offers. Validating used to open a full live
  /// session and wait up to twelve seconds for setupComplete, which could not tell a bad key
  /// from a bad network and reported both with one message. This is the same endpoint the
  /// engine already warms, so a success here is the same access the engine needs.
  static let probeURLString = GeminiEndpoint.modelListURL.absoluteString
  static let timeoutSeconds = 10.0

  /// models.get for one configured model: the cheapest call that fails for a mistyped,
  /// retired, or inaccessible model. The key check alone would pass such a model and the
  /// first real dictation would then fail to open its live session. A name with a "models/"
  /// prefix or any other slash is refused: the runtime clients prepend "models/" themselves,
  /// so accepting it here would pass a name that fails at dictation time.
  static func modelURL(for model: String) -> URL? {
    GeminiEndpoint.modelURL(for: model)
  }

  public static func validate(configuration: EngineConfiguration) async throws {
    try await validate(configuration: configuration, requestStatus: status)
  }

  static func validate(
    configuration: EngineConfiguration, requestStatus: (URL, String) async throws -> Int
  ) async throws {
    guard !configuration.geminiApiKey.isEmpty else {
      throw NSError(
        domain: "Tok.Setup", code: 1,
        userInfo: [NSLocalizedDescriptionKey: "Enter an API key first."])
    }
    // Key first, so a bad key is reported as a bad key and not as a missing model.
    let keyStatus = try await requestStatus(GeminiEndpoint.modelListURL, configuration.geminiApiKey)
    if let problem = message(forStatus: keyStatus) {
      throw failure(code: keyStatus, message: problem)
    }
    // On-demand analysis validates its own model when the user requests it.
    for model in modelsToProbe(configuration) {
      switch try await modelStatus(
        for: model, apiKey: configuration.geminiApiKey, requestStatus: requestStatus)
      {
      case .available: break
      case .invalidModelID:
        throw failure(code: 5, message: "The model name \"\(model)\" is not valid.")
      case .missingAPIKey:
        throw failure(code: 1, message: "Enter an API key first.")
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
    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
    request.timeoutInterval = timeoutSeconds
    // A cached 200 from an earlier key would validate a key that was never sent.
    request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
    let response: URLResponse
    do {
      (_, response) = try await PostProcessingRedirectPolicy.session.data(for: request)
    } catch let error as URLError {
      try Task.checkCancellation()
      throw failure(code: 3, message: message(for: error))
    }
    try Task.checkCancellation()
    guard let http = response as? HTTPURLResponse else {
      throw failure(code: 4, message: "Gemini is unavailable right now.")
    }
    return http.statusCode
  }

  /// nil means the key works. Every other status maps to one short, actionable line.
  static func message(forStatus status: Int) -> String? {
    switch status {
    case 200...299: return nil
    case 401:
      return
        "The API key was rejected. New keys can take up to a minute to activate; wait a minute and try again."
    case 400, 403: return "The API key was rejected. Check the key and try again."
    case 429: return "Rate limited. Try again in a minute."
    case 500...599: return "Gemini is unavailable right now."
    default: return "Gemini could not verify the key. Try again."
    }
  }

  /// Transport failures are a local network problem far more often than a key problem, so
  /// they never accuse the key.
  static func message(for error: URLError) -> String {
    switch error.code {
    case .timedOut: return "Gemini did not respond in time. Try again."
    default: return "No network connection."
    }
  }

  private static func failure(code: Int, message: String) -> NSError {
    NSError(domain: "Tok.Setup", code: code, userInfo: [NSLocalizedDescriptionKey: message])
  }
}
