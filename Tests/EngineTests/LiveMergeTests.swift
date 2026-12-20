// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation
import XCTest

@testable import TokEngine

final class LiveMergeTests: XCTestCase {
  private func overlap(_ committed: String, _ incoming: String) -> Int {
    GeminiLiveClient.transcriptOverlapLength(committed: committed, incoming: incoming)
  }

  func testOverlapCountsWholeWordsOnly() {
    XCTAssertEqual(overlap("hello world", "world today"), 5)
    XCTAssertEqual(overlap("the quick brown fox", "brown fox jumps over"), 9)
    // "world" is the head of "worldly", not a word of its own: trimming it would splice
    // "ly goods" onto the committed text.
    XCTAssertEqual(overlap("hello world", "worldly goods"), 0)
    XCTAssertEqual(overlap("hello", "goodbye"), 0)
    XCTAssertEqual(overlap("", "anything"), 0)
  }

  func testOverlapScanIsCapped() {
    // A run that repeats is the only way one transcript's tail can overlap another's head
    // by more than the cap.
    let shared = String(repeating: "ab ", count: 100)
    XCTAssertGreaterThan(shared.count, 200)
    let measured = overlap("x " + shared, shared + "end")
    // The shared run is longer than the scan cap, so the match is found but bounded.
    XCTAssertGreaterThan(measured, 0)
    XCTAssertLessThanOrEqual(measured, 200)
  }

  func testCorrectedFinalAppendsOnlyTheNewWords() {
    let client = GeminiLiveClient(apiKey: "")
    client.fixtureOpen()
    client.fixtureMessage(["inputTranscription": ["text": "the quick brown fox"]])
    client.fixtureMessage(["inputTranscription": ["text": "brown fox jumps over"]])
    XCTAssertEqual(client.fixtureText(), "the quick brown fox jumps over")
  }

  func testRepeatedFinalAddsNothing() {
    let client = GeminiLiveClient(apiKey: "")
    client.fixtureOpen()
    client.fixtureMessage(["inputTranscription": ["text": "hello there world"]])
    client.fixtureMessage(["inputTranscription": ["text": "there world"]])
    XCTAssertEqual(client.fixtureText(), "hello there world")
  }

  func testUnrelatedFinalStillAppendsWithASeparator() {
    let client = GeminiLiveClient(apiKey: "")
    client.fixtureOpen()
    client.fixtureMessage(["inputTranscription": ["text": "hello"]])
    client.fixtureMessage(["inputTranscription": ["text": "goodbye"]])
    XCTAssertEqual(client.fixtureText(), "hello goodbye")
  }

  /// Naive reference kept solely to verify slice-based `transcriptOverlapLength`.
  private func naiveOverlap(committed: String, incoming: String, limit: Int = 200) -> Int {
    let tail = Array(committed.suffix(limit))
    let head = Array(incoming.prefix(limit))
    let tailStartsAtWordBoundary = tail.count == committed.count
    var length = min(tail.count, head.count)
    while length > 0 {
      let start = tail.count - length
      let wordStart = start == 0 ? tailStartsAtWordBoundary : tail[start - 1].isWhitespace
      let wordEnd =
        length == head.count || head[length].isWhitespace || head[length - 1].isWhitespace
      if Array(tail.suffix(length)) == Array(head.prefix(length)), wordStart, wordEnd {
        return length
      }
      length -= 1
    }
    return 0
  }

  func testOverlapMatchesNaiveReferenceAcrossRandomizedInputs() {
    struct SeededRNG {
      var state: UInt64 = 0x5EED_CAFE_1234_5678
      mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state
      }
      mutating func int(_ upper: Int) -> Int { Int(next() % UInt64(upper)) }
    }
    var rng = SeededRNG()
    let tokens = [
      "a", "ab", "hello", "world", "worldly", "fox", " ", "  ", "\n", "\t", "नमस्ते", "मराठी",
      "e\u{0301}", "foo.", "bar,", "café",
    ]
    func randomText(_ maxTokens: Int) -> String {
      let count = rng.int(maxTokens + 1)
      return (0..<count).map { _ in tokens[rng.int(tokens.count)] }.joined()
    }
    for _ in 0..<400 {
      let base = randomText(18)
      let shared = rng.int(3) == 0 ? "" : randomText(8)
      let committed = base + shared
      let incoming = shared + randomText(12)
      for limit in [0, 1, 5, 16, 200] {
        XCTAssertEqual(
          GeminiLiveClient.transcriptOverlapLength(
            committed: committed, incoming: incoming, limit: limit),
          naiveOverlap(committed: committed, incoming: incoming, limit: limit),
          "limit=\(limit) committed=\(committed.debugDescription) incoming=\(incoming.debugDescription)"
        )
      }
    }
  }
}
