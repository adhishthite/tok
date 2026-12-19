// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import XCTest

@testable import TokEngine

final class GeminiEndpointTests: XCTestCase {
  func testFixedOriginsAndModelIDBoundaries() throws {
    let model = "Gemini_3.5-fixture"
    let get = try XCTUnwrap(GeminiEndpoint.modelURL(for: model))
    let post = try XCTUnwrap(GeminiEndpoint.generateContentURL(for: model))
    XCTAssertEqual(
      get.absoluteString, "https://generativelanguage.googleapis.com/v1beta/models/\(model)")
    XCTAssertEqual(post.absoluteString, get.absoluteString + ":generateContent")
    XCTAssertEqual(GeminiEndpoint.bidiGenerateContentURL.scheme, "wss")
    XCTAssertEqual(GeminiEndpoint.bidiGenerateContentURL.host, get.host)
    XCTAssertTrue(GeminiEndpoint.bidiGenerateContentURL.path.hasSuffix(".BidiGenerateContent"))
    XCTAssertTrue(GeminiEndpoint.isValidModelID(String(repeating: "a", count: 128)))
    for id in [
      "", ".", "a..b", "models/a", "a%2fb", "a\\b", "é", "a\n", "a?b", "a#b",
      String(repeating: "a", count: 129),
    ] {
      XCTAssertNil(GeminiEndpoint.generateContentURL(for: id), id.debugDescription)
      XCTAssertNil(ServiceProbe.modelURL(for: id), id.debugDescription)
    }
  }

  func testTheRESTSessionThatPrewarmsKeepsTheKeyOnTheFixedOrigin() {
    XCTAssertEqual(
      GeminiEndpoint.modelListURL.absoluteString,
      "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1")
    let session = PostProcessingRedirectPolicy.session
    XCTAssertTrue(session.delegate is PostProcessingRedirectPolicy)
    XCTAssertNil(session.configuration.urlCache)
  }

  func testRedirectPolicyDeclinesSameOriginAndCrossOriginRedirects() throws {
    let policy = PostProcessingRedirectPolicy()
    let origin = try XCTUnwrap(GeminiEndpoint.modelURL(for: "fixture"))
    let response = try XCTUnwrap(
      HTTPURLResponse(url: origin, statusCode: 307, httpVersion: nil, headerFields: nil))
    let task = URLSession.shared.dataTask(with: origin)
    defer { task.cancel() }
    for target in [origin, try XCTUnwrap(URL(string: "https://example.invalid"))] {
      var called = false
      policy.urlSession(
        .shared, task: task, willPerformHTTPRedirection: response,
        newRequest: URLRequest(url: target)
      ) {
        called = true
        XCTAssertNil($0)
      }
      XCTAssertTrue(called)
    }
  }

  func testRESTRejectsInvalidModelBeforeStartingNetworkTask() {
    var errorCode: Int?
    GeminiRestClient.transcribe(
      audio: (Data([1]), "audio/flac"), apiKey: "fixture-key", model: "a..b"
    ) {
      if case .failure(let error) = $0 { errorCode = (error as NSError).code }
    }
    XCTAssertEqual(errorCode, -2)
  }
}
