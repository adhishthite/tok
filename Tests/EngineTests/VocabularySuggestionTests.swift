// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation
import SQLite3
import XCTest

@testable import TokEngine

final class VocabularySuggestionTests: XCTestCase {
  func testSuggestionsRoundTripAsVocabularyAndRejectUnsafeSyntax() {
    let raw: [String: Any] = [
      "vocabulary": [
        ["term": "LangGraph", "reason": "Repeated term"],
        ["term": "langgraph", "reason": "Duplicate"],
        ["term": "# hidden"], ["term": "two\nlines"], ["term": "a,b"],
      ],
      "replacements": [
        ["wrong": "cloud code", "right": "Claude Code", "reason": "Repeated correction"],
        ["wrong": "word", "right": "Word"],
        ["wrong": "a b c d e", "right": "term"],
      ],
    ]
    let suggestions = VocabularyAnalyzer.parseSuggestions(raw: raw, known: [])
    XCTAssertEqual(suggestions.map(\.line), ["LangGraph", "cloud code => Claude Code"])
    let config = EngineConfiguration.load(
      values: [:], vocabularyText: suggestions.map(\.line).joined(separator: "\n"))
    XCTAssertEqual(config.customVocabulary, ["LangGraph", "Claude Code"])
    XCTAssertEqual(config.replacementRules.count, 1)
  }

  func testPromptOmitsTimestampsButIncludesAppName() throws {
    // Audit F32: the analysis payload used to carry per-row timestamps with no
    // disclosure. App names stay (they help judge terms); timestamps must not
    // appear anywhere in the built prompt.
    let rows = [
      VocabularyAnalyzer.Row(ts: 1_700_000_000, app: "Xcode", text: "a note about LangGraph")
    ]
    let observed = [
      VocabularyAnalyzer.ObservedCorrection(
        ts: 1_700_000_100, wrong: "cloud code", right: "Claude Code", app: "Slack")
    ]
    let prompt = VocabularyAnalyzer.buildPrompt(
      rows: rows, pairs: [], observed: observed, config: EngineConfiguration())
    XCTAssertTrue(prompt.contains("[Xcode] a note about LangGraph"))
    XCTAssertTrue(prompt.contains("\"cloud code\" -> \"Claude Code\" (Slack)"))
    let timestampPattern = try NSRegularExpression(pattern: #"\d{1,2}-\d{2} \d{2}:\d{2}"#)
    let range = NSRange(prompt.startIndex..., in: prompt)
    XCTAssertNil(timestampPattern.firstMatch(in: prompt, range: range))
  }
  func testAnalyzerModelAndStructuredRequest() throws {
    var config = EngineConfiguration()
    config.geminiModel = "gemini-transcribe-1"
    config.geminiApiKey = "fixture"
    config.analyzeModel = ""
    XCTAssertEqual(VocabularyAnalyzer.analysisModel(config), "gemini-helium")
    for model in ["gemini-helium", "gemini-4-hydrogen", "gemini-3.7-flash"] {
      let gemini4 = model != "gemini-3.7-flash"
      let request = try VocabularyAnalyzer.makeRequest(
        prompt: "fixture", model: model, config: config)
      XCTAssertEqual(request.url, GeminiEndpoint.generateContentURL(for: model))
      let body = try XCTUnwrap(
        JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
      XCTAssertEqual(body["store"] as? Bool, false)
      XCTAssertEqual(body["cacheControl"] as? [String: String], gemini4 ? ["mode": "OFF"] : nil)
      let generation = try XCTUnwrap(body["generationConfig"] as? [String: Any])
      XCTAssertEqual(generation["temperature"] as? Double, gemini4 ? nil : 0.2)
      XCTAssertEqual(generation["maxOutputTokens"] as? Int, gemini4 ? 32768 : 8192)
      XCTAssertEqual(
        (generation["thinkingConfig"] as? [String: String])?["thinkingLevel"],
        gemini4 ? "LOW" : nil)
      let text = try XCTUnwrap((generation["responseFormat"] as? [String: [String: Any]])?["text"])
      XCTAssertEqual(text["mimeType"] as? String, "APPLICATION_JSON")
      let schema = try XCTUnwrap(text["schema"] as? [String: Any])
      let properties = try XCTUnwrap(schema["properties"] as? [String: [String: Any]])
      XCTAssertEqual(schema["required"] as? [String], ["vocabulary", "replacements"])
      let replacements = try XCTUnwrap(properties["replacements"]?["items"] as? [String: Any])
      XCTAssertEqual(replacements["required"] as? [String], ["wrong", "right", "reason"])
    }
    for model in ["gemini-transcribe-1", "gemini..bad"] {
      XCTAssertThrowsError(
        try VocabularyAnalyzer.makeRequest(
          prompt: "fixture", model: model, config: config))
    }
  }

  func testAnalyzerDecodesAllAnswerPartsAndRequiresStop() throws {
    let parts: [[String: Any]] = [
      ["thought": true, "text": "ignored"],
      ["text": #"{"vocabulary":[{"term":"Lang"#],
      ["text": #"Graph","reason":"Repeated"}],"replacements":[]}"#],
    ]
    func response(_ finishReason: String) throws -> Data {
      try JSONSerialization.data(withJSONObject: [
        "candidates": [["content": ["parts": parts], "finishReason": finishReason]],
        "usageMetadata": [
          "promptTokenCount": 12, "candidatesTokenCount": 8, "thoughtsTokenCount": 4,
        ],
      ])
    }
    let raw = try VocabularyAnalyzer.decodeResponse(response("STOP"))
    XCTAssertEqual(
      VocabularyAnalyzer.parseSuggestions(raw: raw, known: []).map(\.line),
      ["LangGraph"])
    XCTAssertThrowsError(try VocabularyAnalyzer.decodeResponse(response("MAX_TOKENS")))
  }

  func testAnalyzerOpensHistoryReadOnlyAndHandlesWALWithoutSidecars() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("history.db").path
    var writer: OpaquePointer?
    XCTAssertEqual(sqlite3_open(path, &writer), SQLITE_OK)
    XCTAssertEqual(
      sqlite3_exec(
        writer, "PRAGMA journal_mode=WAL; CREATE TABLE fixture(a);",
        nil, nil, nil), SQLITE_OK)
    do {
      let db = try VocabularyAnalyzer.openHistory(dbPath: path)
      defer { sqlite3_close(db) }
      XCTAssertEqual(sqlite3_db_readonly(db, "main"), 1)
      XCTAssertEqual(
        sqlite3_exec(db, "INSERT INTO fixture VALUES (1);", nil, nil, nil),
        SQLITE_READONLY)
    }
    XCTAssertEqual(
      sqlite3_wal_checkpoint_v2(writer, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil),
      SQLITE_OK)
    XCTAssertEqual(sqlite3_close(writer), SQLITE_OK)
    let copy = directory.appendingPathComponent("copy.db").path
    try FileManager.default.copyItem(atPath: path, toPath: copy)
    XCTAssertFalse(FileManager.default.fileExists(atPath: copy + "-wal"))
    XCTAssertFalse(FileManager.default.fileExists(atPath: copy + "-shm"))
    let db = try VocabularyAnalyzer.openHistory(dbPath: copy)
    defer { sqlite3_close(db) }
    XCTAssertEqual(sqlite3_exec(db, "SELECT * FROM fixture;", nil, nil, nil), SQLITE_OK)
    XCTAssertEqual(
      sqlite3_exec(db, "INSERT INTO fixture VALUES (1);", nil, nil, nil),
      SQLITE_READONLY)
  }
}
