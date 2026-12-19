// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation
import XCTest

@testable import TokEngine

/// One dead socket can report itself several times: an error message, the failed send, the failed
/// receive, and the cancellation the client asks for itself. It is one loss, and the socket is
/// gone from that moment.
final class LiveConnectionFailureTests: XCTestCase {
  private let eventLock = NSLock()
  private var recordedKinds: [String] = []
  private var keyRejections = 0
  private var setupRejections = 0

  private var kinds: [String] {
    eventLock.lock()
    defer { eventLock.unlock() }
    return recordedKinds
  }

  private var losses: Int { kinds.filter { $0 == "lost_error" }.count }

  private func connectingClient(vocabulary: [String] = []) -> GeminiLiveClient {
    let client = GeminiLiveClient(
      apiKey: "fixture-key", model: "gemini-3.5-transcribe-live", customVocabulary: vocabulary)
    client.fixtureOffline()
    client.onConnectionEvent = { [weak self] kind, _, _ in
      self?.eventLock.lock()
      self?.recordedKinds.append(kind)
      self?.eventLock.unlock()
    }
    client.onAuthRejected = { [weak self] in self?.keyRejections += 1 }
    client.onSetupRejected = { [weak self] in self?.setupRejections += 1 }
    client.connect(reason: "startup")
    return client
  }

  /// What a pending receive reports once its socket is closed or cancelled.
  private func receiveFails(_ client: GeminiLiveClient, epoch: UInt64) {
    client.connectionFailed(
      epoch: epoch, error: NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled))
  }

  private func refuseKey(_ client: GeminiLiveClient) {
    client.fixtureServerMessage(["error": ["message": "API key not valid."]])
  }

  private func reconnectPending(_ client: GeminiLiveClient) -> Bool {
    client.lock.lock()
    defer { client.lock.unlock() }
    return client.hasPendingReconnect
  }

  func testAnErrorMessageAndTheCloseBehindItAreOneKeyRejection() {
    let client = connectingClient()
    for attempt in 1...3 {
      if attempt > 1 { client.connect(expectedConnection: client.fixtureConnectionID) }
      let epoch = client.fixtureConnectionID
      refuseKey(client)
      receiveFails(client, epoch: epoch)
      XCTAssertEqual(losses, attempt, "each socket is lost once")
      XCTAssertEqual(keyRejections, attempt == 3 ? 1 : 0, "attempt \(attempt) of three")
    }
    client.shutdown()
  }

  func testTheKeyRejectionStopLeavesTheClientClosed() {
    let client = connectingClient()
    var task: URLSessionWebSocketTask?
    for attempt in 1...3 {
      if attempt > 1 { client.connect(expectedConnection: client.fixtureConnectionID) }
      task = client.webSocketTask
      refuseKey(client)
      XCTAssertEqual(client.socketStateAtKeydown.state, "closed", "attempt \(attempt)")
    }
    XCTAssertEqual(keyRejections, 1)
    XCTAssertNil(client.webSocketTask)
    XCTAssertNotEqual(task?.state, .running, "the refused socket is cancelled")
    XCTAssertFalse(reconnectPending(client))
    XCTAssertFalse(client.fixtureIdleParkArmed)
    // Key-downs after the stop still read closed and open nothing.
    let events = kinds
    client.wakeIfParked()
    client.startNewTurn()
    XCTAssertEqual(client.socketStateAtKeydown.state, "closed")
    XCTAssertFalse(client.canCommitTurn)
    client.abandonTurn()
    XCTAssertEqual(kinds, events)
    client.shutdown()
  }

  func testTheSetupRejectionStopReportsItsOwnCancellationOnlyOnce() {
    let client = connectingClient(vocabulary: ["Zebrafish"])
    for _ in 0..<2 {
      let epoch = client.fixtureConnectionID
      client.fixtureServerClose(
        code: .invalidFramePayloadData, reason: "Request contains an invalid argument.")
      receiveFails(client, epoch: epoch)
    }
    XCTAssertEqual(kinds, ["connect_startup", "lost_error", "connect_reconnect", "lost_error"])
    XCTAssertEqual(setupRejections, 1)
    XCTAssertEqual(client.socketStateAtKeydown.state, "closed")
    client.shutdown()
  }

  func testAFailedSendAndReceiveOnOneSocketAreOneLoss() {
    let client = connectingClient()
    client.recoveryReady()
    let epoch = client.fixtureConnectionID
    client.writeTransport = { _, _, completion in
      completion(NSError(domain: NSPOSIXErrorDomain, code: 57))
    }
    client.startNewTurn()
    client.recoveryDrain()
    XCTAssertEqual(losses, 1, "the send reported the loss")
    receiveFails(client, epoch: epoch)
    XCTAssertEqual(losses, 1)
    XCTAssertTrue(reconnectPending(client), "the open turn still gets its reconnect")
    XCTAssertEqual(client.socketStateAtKeydown.state, "closed", "no handshake is in flight")
    client.connect(expectedConnection: epoch)
    XCTAssertEqual(client.socketStateAtKeydown.state, "connecting", "the epoch still matches")
    receiveFails(client, epoch: client.fixtureConnectionID)
    XCTAssertEqual(losses, 2, "the next socket is counted on its own")
    client.shutdown()
  }

  func testRacingCallbacksOfOneSocketAreOneLoss() {
    for _ in 0..<20 {
      let client = connectingClient()
      client.recoveryReady()
      client.startNewTurn()
      let before = losses
      let epoch = client.fixtureConnectionID
      DispatchQueue.concurrentPerform(iterations: 8) { _ in receiveFails(client, epoch: epoch) }
      XCTAssertEqual(losses, before + 1)
      client.shutdown()
    }
  }

  func testALateHandshakeReplyDoesNotReviveAFailedSocket() {
    let client = connectingClient()
    client.startNewTurn()
    receiveFails(client, epoch: client.fixtureConnectionID)
    client.recoveryReady()
    XCTAssertFalse(client.isReady)
    XCTAssertFalse(client.canCommitTurn)
    client.shutdown()
  }

  func testAClientWaitingToReconnectStillParks() {
    let client = connectingClient()
    refuseKey(client)
    XCTAssertTrue(reconnectPending(client))
    client.park()
    XCTAssertEqual(client.socketStateAtKeydown.state, "parked")
    XCTAssertFalse(reconnectPending(client), "a locked screen opens no socket")
    XCTAssertEqual(kinds, ["connect_startup", "lost_error"], "there was no socket left to close")
    client.shutdown()
  }
}
