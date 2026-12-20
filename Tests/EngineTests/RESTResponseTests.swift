// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import XCTest

@testable import TokEngine

final class RESTResponseTests: XCTestCase {
  func testMalformedResponseDoesNotExposeItsContents() {
    XCTAssertThrowsError(try RESTResponse.decode(Data("Private fixture response".utf8))) {
      XCTAssertFalse($0.localizedDescription.contains("Private fixture"))
      XCTAssertEqual(($0 as NSError).code, -5)
    }
  }

  func testProviderErrorsKeepStatusWithoutCopyingPrivateMessage() throws {
    let data = try JSONSerialization.data(withJSONObject: [
      "error": ["code": 403, "message": "Private fixture response"]
    ])
    XCTAssertThrowsError(try RESTResponse.decode(data)) {
      XCTAssertEqual(($0 as NSError).code, 403)
      XCTAssertTrue($0.localizedDescription.contains("Tok Settings"))
      XCTAssertFalse($0.localizedDescription.contains("Private fixture"))
    }
  }

  func testSuccessfulEnvelopePassesThroughUnchanged() throws {
    let data = try JSONSerialization.data(withJSONObject: [
      "candidates": [["content": ["parts": [["text": "Hello"]]]]]
    ])
    let decoded = try RESTResponse.decode(data)
    XCTAssertNotNil(decoded["candidates"])
    for code in [400, 401, 403, 404] {
      XCTAssertTrue(RESTResponse.error(code: code).localizedDescription.contains("Tok Settings"))
    }
  }
  func testTranscriptionRequestBodies() throws {
    let labels = ["en-IN", "mr-IN"]
    let vocabulary = ["Word with \"quotes\""]
    for (model, smart, dedicated) in [
      (EngineConfiguration().geminiModel, true, true),
      ("gemini-transcribe-1", false, true),
      ("gemini-3.5-transcribe", false, true),
      ("gemini-Transcribe-2-preview", false, true),
      ("gemini-3.5-flash-lite", false, false),
      ("gemini-helium", false, false),
    ] {
      let data = try GeminiRestClient.requestBody(
        audio: (Data([1, 2, 3]), "audio/flac"), model: model,
        languageCodes: smart ? labels : [], customVocabulary: smart ? vocabulary : [],
        smartTranscription: smart)
      let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
      XCTAssertEqual(body["store"] as? Bool, false)
      XCTAssertEqual(
        body["cacheControl"] as? [String: String], model == "gemini-helium" ? ["mode": "OFF"] : nil)
      let contents = try XCTUnwrap(body["contents"] as? [[String: Any]])
      let parts = try XCTUnwrap(contents.first?["parts"] as? [[String: Any]])
      XCTAssertEqual(
        parts.first?["inlineData"] as? [String: String],
        ["mimeType": "audio/flac", "data": "AQID"])
      let generation = try XCTUnwrap(body["generationConfig"] as? [String: Any])
      if dedicated {
        XCTAssertEqual(parts.count, 1)
        XCTAssertNil(body["systemInstruction"])
        let config = try XCTUnwrap(generation["audioTranscriptionConfig"] as? [String: Any])
        XCTAssertEqual(config["mode"] as? String, smart ? "SMART" : "VERBATIM")
        XCTAssertEqual(config["languageCodes"] as? [String], smart ? labels : nil)
        XCTAssertEqual(config["customVocabulary"] as? [String], smart ? vocabulary : nil)
      } else {
        XCTAssertEqual(parts.count, 2)
        XCTAssertNotNil(body["systemInstruction"])
        XCTAssertNil(generation["audioTranscriptionConfig"])
        if model == "gemini-3.5-flash-lite" {
          XCTAssertEqual(generation["temperature"] as? Int, 0)
          XCTAssertNil(generation["thinkingConfig"])
        }
      }
    }
  }

  func testGemini4FallbackUsesLowestSupportedThinkingLevel() throws {
    for (model, thinkingLevel) in [("gemini-helium", "MINIMAL"), ("gemini-4-hydrogen", "LOW")] {
      let data = try GeminiRestClient.requestBody(
        audio: (Data([1, 2, 3]), "audio/flac"), model: model,
        languageCodes: [], customVocabulary: [], smartTranscription: false)
      let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
      let generation = try XCTUnwrap(body["generationConfig"] as? [String: Any])
      XCTAssertNil(generation["temperature"])
      XCTAssertEqual(
        generation["thinkingConfig"] as? [String: String],
        [
          "thinkingLevel": thinkingLevel
        ])
      XCTAssertEqual(generation["maxOutputTokens"] as? Int, 32_768)
      XCTAssertEqual(body["cacheControl"] as? [String: String], ["mode": "OFF"])
    }
  }

  func testDedicatedSTTBypassesValidationAndQuoteCleanup() throws {
    for text in ["As an AI model, I cannot do that.", "\"These are my words.\""] {
      XCTAssertEqual(
        try GeminiRestClient.validatedTranscript(text, model: "gemini-transcribe-1"), text)
    }
    XCTAssertThrowsError(
      try GeminiRestClient.validatedTranscript(
        "As an AI model, I cannot do that.", model: "gemini-3.5-flash-lite"))
    XCTAssertEqual(
      try GeminiRestClient.validatedTranscript(
        "\"These are my words.\"", model: "gemini-3.5-flash-lite"), "These are my words.")
  }

  func testRetryAfterSupportsAllHTTPDateFormats() {
    let now = Date(timeIntervalSince1970: 784_111_772)
    for header in [
      "5", "Sun, 06 Nov 1994 08:49:37 GMT", "Sunday, 06-Nov-94 08:49:37 GMT",
      "Sun Nov 6 08:49:37 1994", "Sun Nov  6 08:49:37 1994", "Sun Nov   6 08:49:37 1994",
    ] {
      XCTAssertEqual(HTTPRetryAfter.delay(header, now: now), 5, header)
    }
    XCTAssertEqual(HTTPRetryAfter.delay("Sun, 06 Nov 1994 08:49:00 GMT", now: now), 0)
    XCTAssertNil(HTTPRetryAfter.delay("2.5", now: now))
    XCTAssertNil(HTTPRetryAfter.delay("-2", now: now))
  }

  func testRetryAfterEnforcesCapAndHeaderTakesPrecedence() throws {
    let now = Date(timeIntervalSince1970: 784_111_772)
    let url = try XCTUnwrap(GeminiEndpoint.modelURL(for: "fixture"))
    let data = Data(#"{"retryDelay":"2.25s"}"#.utf8)
    let cases: [(String, Double?)] = [
      ("8", 8), ("9", nil), ("Sun, 06 Nov 1994 08:49:41 GMT", nil), ("invalid", 2.25),
    ]
    for (header, expected) in cases {
      let response = HTTPURLResponse(
        url: url, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": header])
      XCTAssertEqual(
        GeminiRestClient.rateLimitRetryDelay(from: data, response: response, now: now), expected)
    }
  }
}
