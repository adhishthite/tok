// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation
import XCTest

@testable import TokEngine

/// An idle client holds no socket it does not need: an idle close parks it, only a key-down or
/// a starting turn wakes it, and shutdown() is final.
final class LiveParkingTests: XCTestCase {
  private var kinds: [String] = []

  private func connectedClient(
    model: String = "gemini-3.5-transcribe-live", ready: Bool = true
  ) -> GeminiLiveClient {
    let client = GeminiLiveClient(apiKey: "fixture-key", model: model)
    client.fixtureOffline()
    client.onConnectionEvent = { [weak self] kind, _, _ in self?.kinds.append(kind) }
    client.connect(reason: "startup")
    if ready { client.recoveryReady() }
    return client
  }

  private func reconnectPending(_ client: GeminiLiveClient) -> Bool {
    client.lock.lock()
    defer { client.lock.unlock() }
    return client.hasPendingReconnect
  }

  func testAnIdleInactivityCloseParksWithoutReconnecting() {
    let client = connectedClient()
    let epoch = client.fixtureConnectionID
    client.fixtureServerClose(
      code: .policyViolation, reason: "The operation was aborted due to inactivity.")
    XCTAssertEqual(client.socketStateAtKeydown.state, "parked")
    XCTAssertNil(client.socketStateAtKeydown.ageMs)
    XCTAssertNil(client.webSocketTask)
    XCTAssertFalse(client.isReady)
    XCTAssertFalse(reconnectPending(client))
    XCTAssertFalse(client.fixtureIdleParkArmed)
    XCTAssertEqual(client.fixtureConnectionID, epoch)
    XCTAssertEqual(kinds, ["connect_startup", "lost_error"])
    // The send and receive callbacks can both report one loss.
    client.connectionFailed(epoch: epoch, error: NSError(domain: "fixture", code: 57))
    XCTAssertEqual(kinds, ["connect_startup", "lost_error"])
    client.shutdown()
  }

  func testEveryIdleLossParks() {
    for (code, reason) in [
      (URLSessionWebSocketTask.CloseCode.policyViolation, "quota exceeded"),
      (.goingAway, "409 conflict"), (.internalServerError, ""), (.normalClosure, "idle timeout"),
    ] {
      let client = connectedClient()
      client.fixtureServerClose(code: code, reason: reason)
      XCTAssertEqual(client.socketStateAtKeydown.state, "parked", reason)
      XCTAssertFalse(reconnectPending(client), reason)
      client.shutdown()
    }
  }

  func testALossDuringATurnStillReconnects() {
    let client = connectedClient()
    client.startNewTurn()
    client.fixtureServerClose(code: .goingAway, reason: "")
    XCTAssertNotEqual(client.socketStateAtKeydown.state, "parked")
    XCTAssertTrue(reconnectPending(client))
    client.shutdown()
  }

  func testWakeOpensOneConnectionAndOnlyWhenParked() {
    let client = connectedClient()
    client.wakeIfParked()
    XCTAssertEqual(kinds, ["connect_startup"], "a ready client is left alone")
    client.park()
    XCTAssertEqual(client.socketStateAtKeydown.state, "parked")
    client.wakeIfParked()
    client.wakeIfParked()
    XCTAssertEqual(kinds, ["connect_startup", "closed_by_client", "connect_wake"])
    XCTAssertEqual(client.socketStateAtKeydown.state, "connecting")
    client.recoveryReady()
    XCTAssertTrue(client.isReady)
    client.disconnect()
    client.wakeIfParked()
    XCTAssertEqual(client.socketStateAtKeydown.state, "closed", "an explicit close stays closed")
    client.shutdown()
  }

  func testATurnStartWakesWithoutCountingAsAConnectionChange() {
    let client = connectedClient()
    client.park()
    client.startNewTurn()
    XCTAssertEqual(client.socketStateAtKeydown.state, "connecting")
    XCTAssertFalse(client.lastConnectionChangedDuringTurn)
    client.recoveryReady()
    XCTAssertFalse(client.lastConnectionChangedDuringTurn)
    XCTAssertTrue(client.canCommitTurn)
    client.shutdown()
  }

  func testAShortTurnCommitsWhileTheClientIsWaking() {
    let probe = LiveWriteProbe()
    let client = connectedClient()
    client.writeTransport = { _, text, completion in
      probe.accept(text, completion)
      completion(nil)
    }
    client.park()
    client.wakeIfParked()
    client.startNewTurn()
    client.sendAudioChunk(Data(count: 320))
    XCTAssertTrue(client.canCommitTurn, "queued audio can wait for the handshake")
    var delivered: String?
    client.commitTurn { if case .success(let value) = $0 { delivered = value.text } }
    client.fixtureDrainWrites()
    XCTAssertEqual(probe.sent.count, 0, "nothing is sent before the handshake")
    client.recoveryReady()
    client.fixtureDrainWrites()
    XCTAssertEqual(probe.sent.count, 3)
    XCTAssertTrue(probe.sent.last?.contains("activityEnd") == true)
    client.fixtureMessage(["inputTranscription": ["text": "Short."], "turnComplete": true])
    XCTAssertEqual(delivered, "Short.")
    client.shutdown()
  }

  func testACommitFailsAtOnceWhenTheWakingHandshakeFails() {
    let client = connectedClient()
    client.park()
    client.startNewTurn()
    client.sendAudioChunk(Data(count: 320))
    var failures = 0
    client.commitTurn { if case .failure = $0 { failures += 1 } }
    client.fixtureDrainWrites()
    XCTAssertEqual(failures, 0)
    client.recoveryConnectionFailure()
    client.fixtureDrainWrites()
    XCTAssertEqual(failures, 1)
    XCTAssertFalse(client.canCommitTurn)
    client.shutdown()
  }

  func testAnOrdinaryReconnectIsNotCommittable() {
    let client = connectedClient(ready: false)
    client.startNewTurn()
    XCTAssertFalse(client.canCommitTurn, "only a wake from the parked state may commit early")
    client.shutdown()
  }

  func testParkLeavesAnOpenTurnAlone() {
    let client = connectedClient()
    client.startNewTurn()
    client.park()
    XCTAssertTrue(client.isReady)
    XCTAssertEqual(kinds, ["connect_startup"])
    client.shutdown()
  }

  func testSystemWakeParksAndNeverConnects() {
    let client = connectedClient()
    client.startNewTurn()
    client.parkAfterSystemWake()
    XCTAssertEqual(client.socketStateAtKeydown.state, "parked")
    XCTAssertFalse(client.canCommitTurn)
    XCTAssertEqual(kinds, ["connect_startup", "closed_by_client"])
    client.shutdown()
  }

  func testAnAgedIdleSessionParksAndAnOpenTurnDefersIt() {
    let idle = connectedClient()
    idle.rotateAgedSession(epoch: idle.fixtureConnectionID)
    XCTAssertEqual(idle.socketStateAtKeydown.state, "parked")
    idle.shutdown()
    let busy = connectedClient()
    busy.startNewTurn()
    busy.rotateAgedSession(epoch: busy.fixtureConnectionID)
    XCTAssertTrue(busy.isReady)
    XCTAssertTrue(busy.rotateWhenIdle)
    busy.shutdown()
  }

  func testAnIdleGoAwayParks() {
    let client = connectedClient()
    client.fixtureServerMessage(["goAway": ["timeLeft": "10s"]])
    XCTAssertEqual(client.socketStateAtKeydown.state, "parked")
    XCTAssertFalse(reconnectPending(client))
    client.shutdown()
  }

  func testASocketThatNeverReportedItsCloseParksAfterTheIdleLimit() {
    let client = connectedClient()
    client.parkIfIdleTooLong(epoch: client.fixtureConnectionID)
    XCTAssertTrue(client.isReady, "recent traffic keeps the session")
    client.lock.lock()
    client.lastSocketActivityAt -= GeminiLiveClient.idleParkSeconds
    client.lock.unlock()
    client.parkIfIdleTooLong(epoch: client.fixtureConnectionID)
    XCTAssertEqual(client.socketStateAtKeydown.state, "parked")
    client.shutdown()
  }

  func testNothingConnectsAfterShutdown() {
    let client = connectedClient()
    client.park()
    client.shutdown()
    let epoch = client.fixtureConnectionID
    let events = kinds
    client.connect()
    client.connect(reason: "wake")
    client.wakeIfParked()
    client.parkAfterSystemWake()
    client.wakeIfParked()
    client.startNewTurn()
    client.abandonTurn()
    XCTAssertNil(client.webSocketTask)
    XCTAssertEqual(client.socketStateAtKeydown.state, "closed")
    XCTAssertEqual(client.fixtureConnectionID, epoch)
    XCTAssertEqual(kinds, events)
  }

  func testConnectsRacingShutdownNeverReachAnInvalidatedSession() {
    for _ in 0..<20 {
      let client = GeminiLiveClient(apiKey: "fixture-key")
      client.fixtureOffline()
      DispatchQueue.concurrentPerform(iterations: 8) { index in
        if index == 3 { client.shutdown() } else { client.connect() }
      }
      XCTAssertNil(client.webSocketTask)
      XCTAssertEqual(client.socketStateAtKeydown.state, "closed")
    }
  }
}
