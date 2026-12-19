// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation
import XCTest

@testable import TokEngine

/// A setup the service refuses gets one more attempt, without custom vocabulary when some was
/// sent, and then the live route stops with an error instead of retrying forever.
final class LiveSetupRejectionTests: XCTestCase {
  private var kinds: [String] = []
  private var setupRejections = 0
  private var keyRejections = 0

  private func connectingClient(vocabulary: [String]) -> GeminiLiveClient {
    let client = GeminiLiveClient(apiKey: "fixture-key", customVocabulary: vocabulary)
    client.fixtureOffline()
    client.onConnectionEvent = { [weak self] kind, _, _ in self?.kinds.append(kind) }
    client.onSetupRejected = { [weak self] in self?.setupRejections += 1 }
    client.onAuthRejected = { [weak self] in self?.keyRejections += 1 }
    client.connect(reason: "startup")
    return client
  }

  private func sendsVocabulary(_ client: GeminiLiveClient) -> Bool {
    let data = try! JSONSerialization.data(withJSONObject: client.setupPayload())
    return String(decoding: data, as: UTF8.self).contains("Zebrafish")
  }

  private func reject(_ client: GeminiLiveClient) {
    client.fixtureServerClose(
      code: .invalidFramePayloadData, reason: "Request contains an invalid argument.")
  }

  func testOneRetryWithoutVocabularyThenStop() {
    let client = connectingClient(vocabulary: ["Zebrafish"])
    XCTAssertTrue(sendsVocabulary(client))
    reject(client)
    XCTAssertFalse(sendsVocabulary(client))
    XCTAssertEqual(client.socketStateAtKeydown.state, "connecting")
    XCTAssertEqual(setupRejections, 0)
    reject(client)
    XCTAssertEqual(setupRejections, 1)
    XCTAssertEqual(keyRejections, 0)
    XCTAssertEqual(client.socketStateAtKeydown.state, "closed")
    client.wakeIfParked()
    client.startNewTurn()
    XCTAssertFalse(client.canCommitTurn)
    client.abandonTurn()
    XCTAssertEqual(
      kinds, ["connect_startup", "lost_error", "connect_reconnect", "lost_error"],
      "no attempt follows the second refusal")
    client.connect()
    XCTAssertTrue(sendsVocabulary(client), "an explicit connect starts over")
    client.shutdown()
  }

  func testAcceptedRetryKeepsWorkingWithoutVocabulary() {
    let client = connectingClient(vocabulary: ["Zebrafish"])
    reject(client)
    client.recoveryReady()
    XCTAssertTrue(client.isReady)
    XCTAssertEqual(setupRejections, 0)
    client.park()
    client.wakeIfParked()
    XCTAssertFalse(sendsVocabulary(client), "a wake does not repeat the refused setup")
    client.shutdown()
  }

  func testARejectionWithoutVocabularyIsAlsoBounded() {
    let client = connectingClient(vocabulary: [])
    reject(client)
    reject(client)
    XCTAssertEqual(setupRejections, 1)
    XCTAssertEqual(kinds.filter { $0.hasPrefix("connect_") }.count, 2)
    client.shutdown()
  }

  func testAServerErrorMessageBeforeSetupCompleteIsARejection() {
    let client = connectingClient(vocabulary: ["Zebrafish"])
    let refusal = ["error": ["message": "Request contains an invalid argument."]]
    client.fixtureServerMessage(refusal)
    XCTAssertFalse(sendsVocabulary(client))
    client.fixtureServerMessage(refusal)
    XCTAssertEqual(setupRejections, 1)
    client.shutdown()
  }

  func testAKeyRejectionKeepsTheThreeStrikeStop() {
    let client = connectingClient(vocabulary: ["Zebrafish"])
    client.fixtureServerClose(code: .invalidFramePayloadData, reason: "API key not valid.")
    XCTAssertTrue(sendsVocabulary(client), "a bad key says nothing about the vocabulary")
    XCTAssertEqual(setupRejections, 0)
    XCTAssertEqual(keyRejections, 0)
    for _ in 0..<2 {
      client.connect(expectedConnection: client.fixtureConnectionID)
      client.fixtureServerClose(code: .invalidFramePayloadData, reason: "API key not valid.")
    }
    XCTAssertEqual(keyRejections, 1)
    XCTAssertEqual(setupRejections, 0)
    client.shutdown()
  }

  func testALostHandshakeIsNotARejection() {
    let client = connectingClient(vocabulary: ["Zebrafish"])
    client.recoveryConnectionFailure()
    XCTAssertTrue(sendsVocabulary(client))
    XCTAssertEqual(client.socketStateAtKeydown.state, "parked")
    client.shutdown()
  }

  func testConversationalSetupUsesTheDocumentedThinkingLevel() throws {
    let client = GeminiLiveClient(apiKey: "", model: "gemini-live-conversational-fixture")
    let setup = try XCTUnwrap(client.setupPayload()["setup"] as? [String: Any])
    let generation = try XCTUnwrap(setup["generationConfig"] as? [String: Any])
    let thinking = try XCTUnwrap(generation["thinkingConfig"] as? [String: Any])
    XCTAssertEqual(thinking["thinkingLevel"] as? String, "MINIMAL")
  }
}
