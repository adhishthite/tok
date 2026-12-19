// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation
import XCTest

@testable import TokEngine

/// SMART mode reports a spoken edit that empties the dictation ("Delete everything") as a
/// finalized transcription with no text. The command itself must not be pasted.
final class LiveClearAllTests: XCTestCase {
  private var results: [String] = []
  private var failures = 0
  private var liveTexts: [String] = []

  private func openClient(smart: Bool = true) -> GeminiLiveClient {
    let client = GeminiLiveClient(apiKey: "", smartTranscription: smart)
    client.onLiveTextUpdate = { [weak self] in self?.liveTexts.append($0) }
    client.fixtureOpen()
    return client
  }

  private func commit(_ client: GeminiLiveClient) {
    client.fixtureCompletion { [weak self] result in
      switch result {
      case .success(let value): self?.results.append(value.text)
      case .failure: self?.failures += 1
      }
    }
  }

  func testServerCompletionSettlesAnEmptiedTurnAtOnce() {
    let client = openClient()
    client.fixtureMessage(["interimInputTranscription": ["text": "Delete everything"]])
    commit(client)
    client.fixtureMessage(["inputTranscription": [:]])
    XCTAssertEqual(liveTexts, ["Delete everything", ""])
    XCTAssertTrue(client.hasReceivedTokens, "an emptied turn does not look like a silent route")
    XCTAssertEqual(results, [])
    client.fixtureMessage(["turnComplete": true])
    XCTAssertEqual(results, [""])
    XCTAssertEqual(client.lastSettlePath, "server_turn_complete")
    client.disconnect()
  }

  func testFinalGraceSettlesAnEmptiedTurnWithoutAServerCompletion() {
    let client = openClient()
    client.fixtureMessage(["inputTranscription": ["text": "First draft."]])
    commit(client)
    client.fixtureMessage(["inputTranscription": ["text": ""]])
    Thread.sleep(forTimeInterval: 0.16)
    client.lock.lock()
    let turn = client.turnID
    client.lock.unlock()
    client.attemptSettle(turn: turn)
    XCTAssertEqual(results, [""])
    XCTAssertEqual(client.lastSettlePath, "final_grace")
    client.disconnect()
  }

  func testSpeechAfterTheEditIsKept() {
    let client = openClient()
    client.fixtureMessage(["inputTranscription": ["text": "First draft."]])
    client.fixtureMessage(["inputTranscription": [:]])
    client.fixtureMessage(["interimInputTranscription": ["text": "Second"]])
    XCTAssertEqual(client.fixtureText(), "Second")
    commit(client)
    client.fixtureMessage([
      "inputTranscription": ["text": "Second draft."], "turnComplete": true,
    ])
    XCTAssertEqual(results, ["Second draft."])
    client.disconnect()
  }

  func testWhitespaceAndVerbatimFinalsDoNotClear() {
    let smart = openClient()
    smart.fixtureMessage(["inputTranscription": ["text": "Keep this."]])
    smart.fixtureMessage(["inputTranscription": ["text": " "]])
    XCTAssertEqual(smart.fixtureText(), "Keep this.")
    smart.disconnect()
    let verbatim = openClient(smart: false)
    verbatim.fixtureMessage(["inputTranscription": ["text": "Keep this."]])
    verbatim.fixtureMessage(["inputTranscription": [:]])
    XCTAssertEqual(verbatim.fixtureText(), "Keep this.")
    verbatim.disconnect()
  }

  func testTheNextTurnStartsClean() {
    let client = openClient()
    client.fixtureMessage(["inputTranscription": [:]])
    client.startNewTurn()
    XCTAssertFalse(client.hasReceivedTokens)
    client.disconnect()
  }
}
