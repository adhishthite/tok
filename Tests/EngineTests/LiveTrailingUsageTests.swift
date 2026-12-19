// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation
import XCTest

@testable import TokEngine

/// usageMetadata can arrive after the turn it describes already pasted, on a socket that was
/// replaced in the meantime. It must reach that turn's token and no other turn.
final class LiveTrailingUsageTests: XCTestCase {
  private struct Report: Equatable {
    let token: UUID
    let input: Int?
    let output: Int?
  }

  private var reports: [Report] = []

  private func readyClient(smart: Bool = true) -> GeminiLiveClient {
    let client = GeminiLiveClient(apiKey: "fixture-key", smartTranscription: smart)
    client.fixtureOffline()
    client.onTrailingUsageUpdate = { [weak self] token, input, output in
      self?.reports.append(Report(token: token, input: input, output: output))
    }
    client.connect()
    client.recoveryReady()
    return client
  }

  private func complete(_ client: GeminiLiveClient, token: UUID) {
    client.startNewTurn(token: token)
    client.fixtureDrainWrites()
    client.fixtureCompletion { _ in }
    client.fixtureMessage(["inputTranscription": ["text": "Words."], "turnComplete": true])
  }

  private func usage(_ input: Int, _ output: Int) -> [String: Any] {
    [
      "usageMetadata": [
        "promptTokenCount": input, "candidatesTokenCount": output,
        "totalTokenCount": input + output,
      ]
    ]
  }

  func testUsageOnTheRetiredSocketGoesToItsOwnTurn() {
    let client = readyClient()
    let first = UUID()
    let second = UUID()
    complete(client, token: first)
    let retired = client.fixtureConnectionID
    client.settleQueue.sync {}
    XCTAssertEqual(client.fixtureConnectionID, retired &+ 1, "the next session is connecting")
    client.startNewTurn(token: second)
    client.recoveryReady()
    client.fixtureServerMessage(
      ["serverContent": ["inputTranscription": ["text": "Late words."]]], epoch: retired)
    XCTAssertEqual(client.fixtureText(), "", "a retired socket contributes usage only")
    client.fixtureServerMessage(usage(120, 9), epoch: retired)
    XCTAssertEqual(reports, [Report(token: first, input: 120, output: 9)])
    XCTAssertNil(client.lastTurnUsage, "the open turn does not inherit the count")
    client.fixtureServerMessage(usage(120, 9), epoch: retired)
    XCTAssertEqual(reports.count, 1, "an unchanged count is not repeated")
    client.shutdown()
  }

  func testTheGraceWindowIsBounded() {
    let client = readyClient()
    complete(client, token: UUID())
    let retired = client.fixtureConnectionID
    client.settleQueue.sync {}
    client.expireRetiredSession(epoch: retired)
    client.fixtureServerMessage(usage(120, 9), epoch: retired)
    XCTAssertEqual(reports, [])
    client.shutdown()
  }

  func testUsageOnAReusedSocketUpdatesTheCompletedTurn() {
    let client = readyClient(smart: false)
    let token = UUID()
    complete(client, token: token)
    XCTAssertNil(client.lastTurnUsage)
    client.fixtureServerMessage(usage(40, 4))
    XCTAssertEqual(reports, [Report(token: token, input: 40, output: 4)])
    XCTAssertEqual(
      client.lastTurnUsage, LiveTokenUsage(inputTokens: 40, outputTokens: 4, totalTokens: 44))
    client.shutdown()
  }

  func testAMissingCountStaysMissing() {
    let client = readyClient(smart: false)
    let token = UUID()
    complete(client, token: token)
    client.fixtureUsage(prompt: 40, response: nil)
    XCTAssertEqual(reports, [Report(token: token, input: 40, output: nil)])
    client.shutdown()
  }

  func testAnAbandonedTurnReportsNothing() {
    let client = readyClient()
    client.startNewTurn()
    client.fixtureDrainWrites()
    let epoch = client.fixtureConnectionID
    client.abandonTurn()
    client.fixtureServerMessage(usage(120, 9), epoch: epoch)
    client.fixtureServerMessage(usage(120, 9))
    XCTAssertEqual(reports, [])
    client.shutdown()
  }
}
