// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation
import SQLite3

public struct VocabularySuggestion: Identifiable, Sendable {
  public let line: String
  public let reason: String
  public var id: String { line.lowercased() }
}

public enum VocabularyAnalysisError: LocalizedError {
  case noAPIKey
  case historyUnavailable
  case insufficientHistory
  case invalidModel
  case invalidResponse
  case http(Int)
  public var errorDescription: String? {
    switch self {
    case .noAPIKey: "Add an API key in Settings before requesting suggestions."
    case .historyUnavailable: "Could not read history. Check the history location in Settings."
    case .insufficientHistory: "Save at least five dictations before requesting suggestions."
    case .invalidModel: "Choose a text model for vocabulary analysis in Settings."
    case .invalidResponse: "Gemini did not return usable suggestions. Try again later."
    case .http(let status):
      "Gemini returned HTTP \(status). Check your connection and API settings."
    }
  }
}

public enum VocabularyAnalyzer {
  struct Row: Sendable {
    let (ts, app, text): (Double, String, String)
  }
  struct ObservedCorrection: Sendable {
    let (ts, wrong, right, app): (Double, String, String, String)
  }
  @concurrent public static func analyze(configuration config: EngineConfiguration, days: Int = 30)
    async throws -> [VocabularySuggestion]
  {
    guard !config.geminiApiKey.isEmpty else { throw VocabularyAnalysisError.noAPIKey }
    let path = HistoryStore.resolvedPath(config)
    let model = analysisModel(config)
    guard GeminiEndpoint.isValidModelID(model), ModelCapabilities.allowsCleanupAndAnalysis(model)
    else { throw VocabularyAnalysisError.invalidModel }
    let (rows, observed) = try loadHistory(dbPath: path, days: max(1, min(365, days)))
    guard rows.count >= 5 else { throw VocabularyAnalysisError.insufficientHistory }
    try Task.checkCancellation()
    let prompt = buildPrompt(
      rows: rows, pairs: findRetryPairs(rows), observed: observed, config: config)
    let raw = try await requestAnalysis(prompt: prompt, model: model, config: config)
    try Task.checkCancellation()
    let terms = config.customVocabulary + config.replacementRules.flatMap { [$0.wrong, $0.right] }
    return parseSuggestions(raw: raw, known: Set(terms.map { $0.lowercased() }))
  }
  private static func validComponent(_ value: String) -> Bool {
    !value.isEmpty && !value.hasPrefix("#") && !value.contains("=>") && !value.contains(",")
      && value.rangeOfCharacter(from: .newlines) == nil
  }
  static func analysisModel(_ config: EngineConfiguration) -> String {
    config.analyzeModel.isEmpty ? ModelCatalog.defaultAnalyzeModel : config.analyzeModel
  }
  static func makeRequest(prompt: String, model: String, config: EngineConfiguration) throws
    -> URLRequest
  {
    guard let url = GeminiEndpoint.generateContentURL(for: model),
      ModelCapabilities.allowsCleanupAndAnalysis(model)
    else { throw VocabularyAnalysisError.invalidModel }
    func arraySchema(fields: [String], limit: Int) -> [String: Any] {
      [
        "type": "array", "maxItems": limit,
        "items": [
          "type": "object", "required": fields,
          "properties": Dictionary(uniqueKeysWithValues: fields.map { ($0, ["type": "string"]) }),
        ] as [String: Any],
      ]
    }
    let schema: [String: Any] = [
      "type": "object", "required": ["vocabulary", "replacements"],
      "properties": [
        "vocabulary": arraySchema(fields: ["term", "reason"], limit: 15),
        "replacements": arraySchema(fields: ["wrong", "right", "reason"], limit: 10),
      ],
    ]
    var generation: [String: Any] = [
      "maxOutputTokens": ModelCapabilities.recommendedMaxOutputTokens(model),
      "responseFormat": ["text": ["mimeType": "APPLICATION_JSON", "schema": schema]],
    ]
    if !ModelCapabilities.isGemini4Family(model) { generation["temperature"] = 0.2 }
    if let level = ModelCapabilities.defaultAnalyzeThinkingLevel(model) {
      generation["thinkingConfig"] = ["thinkingLevel": level]
    }
    var body: [String: Any] = [
      "store": false,
      "contents": [["parts": [["text": prompt]]]],
      "generationConfig": generation,
    ]
    if ModelCapabilities.supportsCacheControl(model) { body["cacheControl"] = ["mode": "OFF"] }
    return try GeminiHTTPClient.makeRequest(
      url: url, method: "POST", apiKey: config.geminiApiKey,
      timeout: 30, contentType: "application/json",
      httpBody: JSONSerialization.data(withJSONObject: body))
  }
  private static let session = PostProcessingRedirectPolicy.makeSession(resourceTimeout: 45)
  private static func requestAnalysis(prompt: String, model: String, config: EngineConfiguration)
    async throws -> [String: Any]
  {
    let request = try makeRequest(prompt: prompt, model: model, config: config)
    let (data, response) = try await session.data(for: request)
    guard let response = response as? HTTPURLResponse else {
      throw VocabularyAnalysisError.invalidResponse
    }
    guard (200...299).contains(response.statusCode) else {
      throw VocabularyAnalysisError.http(response.statusCode)
    }
    return try decodeResponse(data)
  }
  static func decodeResponse(_ data: Data) throws -> [String: Any] {
    guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { throw VocabularyAnalysisError.invalidResponse }
    if let usage = json["usageMetadata"] as? [String: Any] {
      let input = (usage["promptTokenCount"] as? Int).map(String.init) ?? "unknown"
      let output = (usage["candidatesTokenCount"] as? Int).map(String.init) ?? "unknown"
      let thinking = (usage["thoughtsTokenCount"] as? Int).map(String.init) ?? "unknown"
      Log.info("ANALYZE", "Usage tokens: input=\(input) output=\(output) thinking=\(thinking)")
    }
    guard case .text(let text) = GenerateContentDecoder.decode(json),
      let result = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
    else { throw VocabularyAnalysisError.invalidResponse }
    return result
  }
  static func openHistory(dbPath: String) throws -> OpaquePointer {
    guard let db = SQLiteConnection.openReadOnlyQuery(path: dbPath) else {
      throw VocabularyAnalysisError.historyUnavailable
    }
    return db
  }
  static func loadHistory(dbPath: String, days: Int) throws -> ([Row], [ObservedCorrection]) {
    let db = try openHistory(dbPath: dbPath)
    defer { sqlite3_close(db) }
    let since = SQLiteValue.double(Date().timeIntervalSince1970 - Double(days) * 86400)
    func prepare(_ sql: String) -> OpaquePointer? {
      var stmt: OpaquePointer?
      guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
      since.bind(to: stmt, index: 1)
      return stmt
    }
    let query = """
      SELECT ts_epoch, app_name, text FROM transcriptions
      WHERE outcome='success' AND length(trim(text)) > 0 AND ts_epoch >= ?
      ORDER BY ts_epoch DESC LIMIT 500
      """
    // Older databases predate app_name and the corrections table.
    guard
      let stmt = prepare(query) ?? prepare(query.replacingOccurrences(of: "app_name", with: "NULL"))
    else {
      Log.error("ANALYZE", "Failed to query history: \(SQLiteConnection.lastError(db))")
      throw VocabularyAnalysisError.historyUnavailable
    }
    defer { sqlite3_finalize(stmt) }
    var rows: [Row] = []
    var budget = 300_000
    while sqlite3_step(stmt) == SQLITE_ROW {
      guard let bytes = sqlite3_column_text(stmt, 2) else { continue }
      let text = String(cString: bytes)
      budget -= text.count
      if budget < 0 {
        Log.warn(
          "ANALYZE",
          "Payload cap reached - older transcripts beyond \(rows.count) rows were dropped.")
        break
      }
      rows.append(
        .init(ts: sqlite3_column_double(stmt, 0), app: SQLiteConnection.text(stmt, 1), text: text))
    }
    var pairs: [ObservedCorrection] = []
    let sql =
      "SELECT ts_epoch, wrong_text, right_text, app_name FROM corrections WHERE ts_epoch >= ? ORDER BY ts_epoch DESC LIMIT 200"
    if let pair = prepare(sql) {
      defer { sqlite3_finalize(pair) }
      while sqlite3_step(pair) == SQLITE_ROW {
        guard let wrong = SQLiteConnection.optionalText(pair, 1),
          let right = SQLiteConnection.optionalText(pair, 2)
        else { continue }
        pairs.append(
          .init(
            ts: sqlite3_column_double(pair, 0), wrong: wrong, right: right,
            app: SQLiteConnection.text(pair, 3)))
      }
    }
    return (rows, pairs)
  }
  static func findRetryPairs(_ rows: [Row]) -> [(older: Row, newer: Row)] {
    zip(rows.dropFirst(), rows).filter { older, newer in
      guard newer.ts - older.ts <= 120 else { return false }
      let (a, b) = (tokenSet(older.text), tokenSet(newer.text))
      return a != b && 2 * a.intersection(b).count >= a.union(b).count
    }
  }
  private static func tokenSet(_ text: String) -> Set<String> {
    Set(text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
  }
  // Internal for tests verifying no timestamps leave the device.
  static func buildPrompt(
    rows: [Row], pairs: [(older: Row, newer: Row)], observed: [ObservedCorrection],
    config: EngineConfiguration
  ) -> String {
    func block(_ items: [String], _ separator: String = "\n") -> String {
      items.isEmpty ? "(none)" : items.joined(separator: separator)
    }
    func app(_ name: String) -> String { name.isEmpty ? "?" : name }
    let existingBlock = block(
      config.customVocabulary + config.replacementRules.map { "\($0.wrong) => \($0.right)" })
    let transcriptBlock = rows.map { "[\(app($0.app))] \($0.text)" }.joined(separator: "\n")
    let pairBlock = block(
      pairs.prefix(20).map { "A: \($0.older.text)\nB: \($0.newer.text)" }, "\n---\n")
    let contextBlock =
      config.analyzeContext.isEmpty
      ? ""
      : "\nABOUT THE USER (use this to judge what a garbled phrase plausibly meant):\n\(config.analyzeContext)\n"
    let observedBlock = block(
      observed.map { "\"\($0.wrong)\" -> \"\($0.right)\" (\(app($0.app)))" })
    return """
      You are analyzing a user's voice-dictation history to improve their speech-to-text setup.
      Below are their recent transcriptions (newest first, each prefixed with the app dictated into), their EXISTING custom vocabulary, and detected re-dictation pairs.
      \(contextBlock)
      Find two things:
      1. "vocabulary": domain terms the user says repeatedly that a recognizer is likely to mangle - product names, people/company names, acronyms, technical jargon, non-English words. These become recognition-boost hints. Judge by repetition across MANY transcripts, only suggest terms actually present in the transcripts, and never repeat a term already in the existing vocabulary.
      2. "replacements": misrecognitions, fixed later by deterministic "wrong => right" rules.
         - The existing vocabulary is your primary target list: hunt for garbled or phonetic variants of exactly those terms (e.g. "cloud code" when the vocabulary has "Claude Code").
         - The wrong form must appear verbatim in the transcriptions. The right form does NOT have to appear anywhere - infer it from the existing vocabulary, the app column, the user description, and world knowledge.
         - A single occurrence is enough when the intended term is unambiguous in its sentence; otherwise require repetition.
         - In a re-dictation pair, the words differing between A and B are usually the correction (B is what the user meant).
         - The OBSERVED TYPED CORRECTIONS are ground truth (the user manually fixed the pasted text): propose each as a rule unless already covered by the existing vocabulary or clearly a one-off contextual edit.
         - Never suggest a rule for grammar, style, punctuation, or capitalization-only differences - only real word substitutions.
         - Each side at most 4 words, and only propose a rule if this user would essentially never mean the wrong form literally: the rule fires on every future dictation.

      Hard rules:
      - At most 15 vocabulary terms and 10 replacements; fewer is better than padded.
      - Each reason is at most 12 words and cites the evidence (e.g. "appears 9 times", "re-dictation pair", "vocabulary term 'Claude Code' garbled").
      - If there is nothing worth suggesting, return empty arrays.

      Respond with strict JSON only, exactly this shape:
      {"vocabulary": [{"term": "", "reason": ""}], "replacements": [{"wrong": "", "right": "", "reason": ""}]}

      EXISTING VOCABULARY:
      \(existingBlock)

      RE-DICTATION PAIRS (older A, then newer B):
      \(pairBlock)

      OBSERVED TYPED CORRECTIONS (the user edited the pasted text; ground truth):
      \(observedBlock)

      TRANSCRIPTIONS:
      \(transcriptBlock)
      """
  }

  static func parseSuggestions(raw: [String: Any], known: Set<String>) -> [VocabularySuggestion] {
    var seen = known
    func entries(_ key: String, limit: Int, fields: [String]) -> [VocabularySuggestion] {
      let rows = raw[key] as? [[String: Any]] ?? []
      return rows.prefix(limit).compactMap { row in
        let parts = fields.compactMap {
          (row[$0] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard parts.count == fields.count, parts.allSatisfy(validComponent), let first = parts.first
        else { return nil }
        if fields.count == 1 {
          guard first.count <= 60 else { return nil }
        } else {
          guard first.lowercased() != parts[1].lowercased(),
            parts.allSatisfy({ $0.count <= 80 && $0.split(separator: " ").count <= 4 })
          else { return nil }
        }
        guard seen.insert(first.lowercased()).inserted else { return nil }
        return .init(line: parts.joined(separator: " => "), reason: row["reason"] as? String ?? "")
      }
    }
    return entries("vocabulary", limit: 15, fields: ["term"])
      + entries("replacements", limit: 10, fields: ["wrong", "right"])
  }
}
