// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

/// One line of an analyzer run. Counts and timings only: suggestions can quote the history they
/// came from, so their text is never written.
struct AnalyzerRow: Encodable {
  let runId: String
  let startedAt: String
  let arm: String
  let round: Int
  let turnInBlock = 0
  let mode = "analyze"
  let model: String
  let historyRows: Int
  let observedCorrections: Int
  let promptChars: Int
  /// Reading the history and building the request, with nothing sent.
  let prepareMs: Double

  /// "offline" when only the local stage ran, otherwise "success", "http_error",
  /// "invalid_response" or "error".
  var outcome = "offline"
  var roundtripMs: Double?
  var httpStatus: Int?
  /// The response text parsed as JSON and matched the requested schema exactly.
  var schemaValid: Bool?
  var vocabularyCount: Int?
  var replacementCount: Int?
  /// Suggestions left after the app's own validation.
  var acceptedCount: Int?
  var inputTokens: Int?
  var outputTokens: Int?
  var thinkingTokens: Int?
  var tokensMetered: Bool?
  var failures: [String] = []
}
