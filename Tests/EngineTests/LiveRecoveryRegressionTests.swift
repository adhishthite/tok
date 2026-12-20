// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation
import XCTest

@testable import TokEngine

final class LiveRecoveryRegressionTests: XCTestCase {
  func testReferenceFixtures() throws {
    // Transport callbacks are controlled without opening a network connection.

    let startupProbe = LiveWriteProbe()
    let startupClient = GeminiLiveClient(apiKey: "fixture-key")
    startupClient.recoveryFixture(startupProbe)
    startupClient.connectTransport = { _, _ in }
    startupClient.startNewTurn()
    startupClient.sendAudioChunk(Data([1, 2]))
    startupClient.sendAudioChunk(Data([3, 4]))
    startupClient.recoveryDrain()
    check(startupProbe.sent.isEmpty, "startup audio waits for setup")
    check(
      startupClient.recoveryPending == 3 && !startupClient.recoveryGap,
      "entire startup prefix retained")
    startupClient.recoveryConnectionFailure()
    check(
      !startupClient.recoveryGap && startupClient.recoveryPending == 3,
      "unsent prefix survives setup failure")
    startupClient.connect(expectedConnection: startupClient.fixtureConnectionID)
    startupClient.recoveryReady()
    check(startupProbe.sent.count == 1, "only one frame is in flight at a time")
    startupProbe.finish(0)
    startupClient.recoveryDrain()
    check(startupProbe.sent.count == 2, "the next frame follows its predecessor's completion")
    startupProbe.finish(1)
    startupClient.recoveryDrain()
    check(
      startupProbe.sent.count == 3
        && startupProbe.sent[0].contains("activityStart")
        && startupProbe.sent[1].contains("AQI=")
        && startupProbe.sent[2].contains("AwQ="),
      "startup prefix is sent in FIFO order after setup")
    var recoveryCommitResults = 0
    startupClient.commitTurn { _ in recoveryCommitResults += 1 }
    startupClient.recoveryDrain()
    check(
      startupProbe.sent.count == 3 && startupClient.recoveryPending == 2
        && recoveryCommitResults == 0,
      "terminal frame waits for the audio ahead of it")
    startupProbe.finish(2)
    startupClient.recoveryDrain()
    check(
      startupProbe.sent.count == 4 && startupProbe.sent[3].contains("activityEnd"),
      "terminal frame follows the last audio")
    check(recoveryCommitResults == 0, "still waiting for terminal write completion")
    startupClient.disconnect()
    check(
      recoveryCommitResults == 1 && startupClient.recoveryPending == 0,
      "disconnect settles once and releases writes")
    startupProbe.finish(3)
    startupClient.recoveryDrain()
    check(recoveryCommitResults == 1, "late write callback cannot settle twice")

    let boundedClient = GeminiLiveClient(apiKey: "")
    boundedClient.startNewTurn()
    boundedClient.recoverySend(String(repeating: "x", count: 256 * 1024))
    check(
      boundedClient.recoveryGap && boundedClient.recoveryPending == 0,
      "overflow rejects incomplete Live turn")
    boundedClient.startNewTurn()
    check(
      !boundedClient.recoveryGap && boundedClient.recoveryPending == 1,
      "next turn clears failed backlog")
    boundedClient.recoveryExpire()
    check(
      boundedClient.recoveryGap && boundedClient.recoveryPending == 0,
      "startup timeout releases backlog")
    boundedClient.abandonTurn()

    let failureProbe = LiveWriteProbe()
    let failureClient = GeminiLiveClient(apiKey: "")
    failureClient.recoveryFixture(failureProbe)
    failureClient.startNewTurn()
    failureClient.recoveryReady()
    failureClient.sendAudioChunk(Data([8]))
    failureClient.recoveryDrain()
    let pendingCommitFinished = DispatchSemaphore(value: 0)
    var pendingCommitCount = 0
    failureClient.commitTurn { result in
      if case .success = result { XCTFail("incomplete stream succeeded") }
      pendingCommitCount += 1
      pendingCommitFinished.signal()
    }
    failureProbe.finish(0, error: NSError(domain: "fixture", code: 1))
    failureClient.recoveryDrain()
    check(
      pendingCommitFinished.wait(timeout: .now() + 1) == .success && pendingCommitCount == 1,
      "pending commit fails once on send error")
    check(
      failureClient.recoveryGap && failureClient.recoveryPending == 0,
      "transport failure invalidates whole stream")
    failureClient.startNewTurn()
    failureProbe.finish(0)
    failureClient.recoveryDrain()
    check(
      !failureClient.recoveryGap && failureClient.recoveryPending == 1,
      "stale callback cannot consume next turn")
    failureClient.disconnect()

    // The legacy triple terminator stays available behind WS_ENDPOINT_ALIGNED=false.
    let endingProbe = LiveWriteProbe()
    let endingClient = GeminiLiveClient(apiKey: "", endpointAligned: false)
    endingClient.recoveryFixture(endingProbe)
    endingClient.startNewTurn()
    endingClient.recoveryReady()
    endingProbe.finish(0)
    endingClient.recoveryDrain()
    endingClient.fixtureMessage(["inputTranscription": ["text": "Complete words."]])
    var endingResults = 0
    var endingText = ""
    endingClient.commitTurn { result in
      endingResults += 1
      if case .success(let value) = result { endingText = value.text }
    }
    endingClient.recoveryDrain()
    endingClient.recoveryForceSettleAge()
    check(
      endingResults == 0 && endingClient.recoveryPending == 3,
      "timer cannot settle while terminators are pending")
    endingClient.fixtureMessage(["turnComplete": true])
    check(
      endingResults == 0 && endingClient.recoveryPending == 3,
      "server completion waits for terminators without dropping them")
    endingProbe.finish(1)
    endingClient.recoveryDrain()
    endingProbe.finish(2)
    endingClient.recoveryDrain()
    check(endingResults == 0, "partial terminator completion cannot settle")
    endingProbe.finish(3)
    endingClient.recoveryDrain()
    check(
      endingResults == 1 && endingText == "Complete words.",
      "early server completion retained until all terminators finish")
    endingProbe.finish(3)
    endingClient.recoveryDrain()
    check(endingResults == 1, "duplicate terminal callback cannot settle twice")
    endingClient.disconnect()

    let expiredEndProbe = LiveWriteProbe()
    let expiredEndClient = GeminiLiveClient(apiKey: "")
    expiredEndClient.recoveryFixture(expiredEndProbe)
    expiredEndClient.startNewTurn()
    expiredEndClient.recoveryReady()
    expiredEndProbe.finish(0)
    expiredEndClient.recoveryDrain()
    expiredEndClient.fixtureMessage([
      "inputTranscription": ["text": "Never paste this partial turn."]
    ])
    var expiredEndResults = 0
    expiredEndClient.commitTurn { result in
      if case .success = result { XCTFail("expired terminator succeeded") }
      expiredEndResults += 1
    }
    expiredEndClient.recoveryDrain()
    expiredEndClient.fixtureMessage(["turnComplete": true])
    expiredEndClient.recoveryExpire()
    check(
      expiredEndResults == 1 && expiredEndClient.recoveryGap,
      "expired terminator fails even after early server completion")
    expiredEndProbe.finish(1)
    expiredEndClient.recoveryDrain()
    check(expiredEndResults == 1, "expired terminator late callback does not settle twice")
    expiredEndClient.disconnect()

  }

  func testSingleActiveWriteDeadlineTimerIsReusedAcrossWrites() {
    let probe = LiveWriteProbe()
    let client = GeminiLiveClient(apiKey: "")
    client.recoveryFixture(probe)
    client.startNewTurn()
    client.recoveryReady()
    client.sendAudioChunk(Data([1, 2]))
    client.sendAudioChunk(Data([3, 4]))
    client.recoveryDrain()
    client.lock.lock()
    let firstTimer = client.writeDeadline
    client.lock.unlock()
    XCTAssertNotNil(firstTimer)
    probe.finish(0)
    client.recoveryDrain()
    client.lock.lock()
    let afterFirst = client.writeDeadline
    client.lock.unlock()
    XCTAssertTrue(afterFirst === firstTimer, "completing head write must not recreate timer")
    probe.finish(1)
    client.recoveryDrain()
    probe.finish(2)
    client.recoveryDrain()
    client.lock.lock()
    let afterAll = client.writeDeadline
    client.lock.unlock()
    XCTAssertNil(afterAll, "draining all writes clears the timer")
    client.disconnect()
  }

  func testTerminalFrameOrdersBehindQueuedAudioWithImmediateCommit() {
    let probe = LiveWriteProbe()
    let client = GeminiLiveClient(apiKey: "fixture-key", smartTranscription: false)
    client.connectTransport = { _, _ in }
    client.writeTransport = { _, text, completion in probe.accept(text, completion) }
    client.connect()
    client.recoveryReady()
    client.startNewTurn()
    client.sendAudioChunk(Data([1, 2]))
    client.sendAudioChunk(Data([3, 4]))
    client.commitTurn { _ in }
    for index in 0..<3 {
      client.recoveryDrain()
      XCTAssertEqual(probe.sent.count, index + 1, "a frame never overtakes the one in flight")
      probe.finish(index)
    }
    client.recoveryDrain()
    XCTAssertEqual(probe.sent.count, 4)
    XCTAssertTrue(probe.sent[0].contains("activityStart"))
    XCTAssertTrue(probe.sent[1].contains("AQI="))
    XCTAssertTrue(probe.sent[2].contains("AwQ="))
    XCTAssertTrue(probe.sent[3].contains("activityEnd"))
    client.shutdown()
  }

  /// Completes writes on a concurrent queue, as URLSession's delegate queue may, and records any
  /// send that starts before the previous one has finished.
  func testConcurrentSendersNeverOverlapOrReorderFrames() {
    let client = GeminiLiveClient(apiKey: "fixture-key", smartTranscription: false)
    client.connectTransport = { _, _ in }
    let lock = NSLock()
    var sent: [String] = []
    var (inFlight, overlaps) = (0, 0)
    let done = expectation(description: "activityEnd written")
    client.writeTransport = { _, text, completion in
      lock.withLock {
        sent.append(text)
        inFlight += 1
        if inFlight > 1 { overlaps += 1 }
      }
      DispatchQueue.global().async {
        lock.withLock { inFlight -= 1 }
        completion(nil)
        if text.contains("activityEnd") { done.fulfill() }
      }
    }
    client.connect()
    client.recoveryReady()
    client.startNewTurn()
    let chunks = (0..<200).map { Data([UInt8($0), 1]) }
    for chunk in chunks { client.sendAudioChunk(chunk) }
    client.commitTurn { _ in }
    wait(for: [done], timeout: 5)
    let frames = lock.withLock { sent }
    XCTAssertEqual(overlaps, 0)
    XCTAssertTrue(frames.first?.contains("activityStart") == true)
    XCTAssertEqual(
      Array(frames.dropFirst().dropLast()), chunks.map(GeminiLiveClient.audioChunkFrame))
    client.shutdown()
  }

  func testAStaleDeadlineTimerCannotClearItsSuccessor() {
    let probe = LiveWriteProbe()
    let client = GeminiLiveClient(apiKey: "")
    client.recoveryFixture(probe)
    client.startNewTurn()
    client.recoveryReady()
    let stale = client.lock.withLock { client.writeDeadlineToken }
    probe.finish(0)
    client.recoveryDrain()
    XCTAssertNil(client.lock.withLock { client.writeDeadline })

    client.sendAudioChunk(Data([1, 2]))
    let armed = client.lock.withLock { client.writeDeadline }
    let token = client.lock.withLock { client.writeDeadlineToken }
    XCTAssertNotNil(armed)
    XCTAssertNotEqual(token, stale)
    // The first timer had already fired and was waiting for the lock when it was replaced. The
    // turn is the same, so only the token tells the two apart.
    client.lock.withLock { client.pendingWrites[0].admittedAt -= 10 }
    client.checkWriteDeadline(token: stale)
    XCTAssertTrue(client.lock.withLock { client.writeDeadline } === armed)
    XCTAssertFalse(client.recoveryGap, "a stale timer neither clears nor expires the new deadline")
    client.checkWriteDeadline(token: token)
    XCTAssertTrue(client.recoveryGap, "the armed timer still enforces the limit")
    client.disconnect()
  }
}
