// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation
import XCTest

@testable import TokEngine

/// A commit's end signals belong to one turn on one connection. An abandon and a quick re-press
/// must never let them close the next turn.
final class LiveCommitBindingTests: XCTestCase {
  private func readyClient(_ probe: LiveWriteProbe) -> GeminiLiveClient {
    let client = GeminiLiveClient(apiKey: "fixture-key", smartTranscription: false)
    client.connectTransport = { _, _ in }
    client.writeTransport = { _, text, completion in probe.accept(text, completion) }
    client.connect()
    client.recoveryReady()
    return client
  }

  func testAStaleCommitSendsNothingIntoTheNextTurn() {
    let probe = LiveWriteProbe()
    let client = readyClient(probe)
    client.startNewTurn()
    client.recoveryDrain()
    client.lock.lock()
    let stale = client.turnID
    client.lock.unlock()
    client.abandonTurn()
    client.recoveryReady()
    client.startNewTurn()
    client.recoveryDrain()
    let pending = client.recoveryPending
    var failures = 0
    client.beginCommit(turn: stale) { if case .failure = $0 { failures += 1 } }
    client.recoveryDrain()
    XCTAssertEqual(failures, 1)
    XCTAssertFalse(client.isCommitting)
    XCTAssertEqual(client.recoveryPending, pending)
    XCTAssertFalse(probe.sent.contains { $0.contains("activityEnd") })
    client.shutdown()
  }

  func testEndSignalsAreQueuedBeforeBeginCommitReturns() {
    let probe = LiveWriteProbe()
    let client = readyClient(probe)
    client.startNewTurn()
    client.recoveryDrain()
    probe.finish(0)
    client.recoveryDrain()
    client.sendQueue.suspend()
    client.fixtureBeginCommit { _ in }
    XCTAssertTrue(client.isCommitting)
    XCTAssertEqual(client.recoveryPending, 1)
    client.sendQueue.resume()
    client.recoveryDrain()
    XCTAssertTrue(probe.sent.last?.contains("activityEnd") == true)
    client.shutdown()
  }

  func testConcurrentAbandonAndRepressNeverLeakEndSignals() {
    for _ in 0..<100 {
      let sent = LiveWriteProbe()
      let client = readyClient(sent)
      client.writeTransport = { _, text, completion in
        sent.accept(text, completion)
        completion(nil)
      }
      client.startNewTurn()
      client.fixtureDrainWrites()
      client.lock.lock()
      let turn = client.turnID
      client.lock.unlock()
      DispatchQueue.concurrentPerform(iterations: 2) { index in
        if index == 0 {
          client.beginCommit(turn: turn) { _ in }
        } else {
          client.abandonTurn()
          client.startNewTurn()
        }
      }
      client.fixtureDrainWrites()
      XCTAssertFalse(client.isCommitting, "the re-pressed turn was never committed")
      client.lock.lock()
      let leaked = client.pendingWrites.contains { $0.text.contains("activityEnd") }
      client.lock.unlock()
      XCTAssertFalse(leaked)
      client.shutdown()
    }
  }
}
