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

  /// Returns the connection the turn ran on. Its replacement starts on settleQueue as soon as the
  /// turn completes, so reading the id afterwards would race it.
  @discardableResult
  private func complete(_ client: GeminiLiveClient, token: UUID) -> UInt64 {
    client.startNewTurn(token: token)
    client.fixtureDrainWrites()
    let connection = client.fixtureConnectionID
    client.fixtureCompletion { _ in }
    client.fixtureMessage(["inputTranscription": ["text": "Words."], "turnComplete": true])
    return connection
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
    let retired = complete(client, token: first)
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
    let retired = complete(client, token: UUID())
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

  func testRetirementKeepsTheCompletedSocketForUsageAndDropsItsStandby() throws {
    let client = readyClient()
    let token = UUID()
    // Hold the reconnect that follows a SMART turn, so retirement runs before it.
    client.settleQueue.suspend()
    let retired = complete(client, token: token)
    let socket = try XCTUnwrap(client.webSocketTask)
    XCTAssertNotNil(client.standby)
    XCTAssertTrue(client.retireForUsage())
    XCTAssertNil(client.standby)
    client.settleQueue.resume()
    client.settleQueue.sync {}
    XCTAssertEqual(client.socketStateAtKeydown.state, "closed", "the held reconnect is refused")
    // A socket promoted from standby still carries its old epoch, so the task names its owner.
    let message = try JSONSerialization.data(withJSONObject: usage(120, 9))
    client.handleIncomingMessage(.data(message), epoch: 1 << 63 | 1, task: socket)
    XCTAssertEqual(reports, [Report(token: token, input: 120, output: 9)])
    client.shutdown()
    client.fixtureServerMessage(usage(130, 10), epoch: retired)
    XCTAssertEqual(reports.count, 1, "shutdown ends the usage window")
  }

  func testRetirementWithoutACompletedTurnHasNothingToWaitFor() {
    let client = readyClient()
    XCTAssertFalse(client.retireForUsage())
    client.connect()
    XCTAssertNil(client.webSocketTask)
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

  // MARK: Through the engine into history

  /// An engine with one live turn committed and waiting for its transcript. VERBATIM keeps the
  /// socket, so nothing here depends on the retired socket's grace timer.
  private func committedEngine(
    configure: (inout EngineConfiguration) -> Void = { _ in },
    cleanup: PostProcessingStage.Request? = nil
  ) -> DictationEngine {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var config = EngineConfiguration()
    config.geminiApiKey = "fixture-key"
    config.smartTranscription = false
    config.restFallbackTimeout = 30
    config.soundFeedback = false
    config.duckAudio = false
    config.learnCorrections = false
    config.historyDbPath = directory.appendingPathComponent("history.db").path
    config.postRollMs = 0
    config.micIdleTimeoutSec = 0
    config.keepMicrophoneWarm = true
    config.liveInputPricePer1M = 2
    config.liveOutputPricePer1M = 10
    config.restInputPricePer1M = 500
    config.restOutputPricePer1M = 500
    configure(&config)
    let engine = DictationEngine(config: config, delivery: .sink { _ in })
    engine.restTranscribe = { _, _ in CancellableRequest() }
    if let cleanup {
      engine.postProcessingStage = PostProcessingStage(queue: engine.sessionQueue, request: cleanup)
    }
    let client = engine.liveClient!
    client.fixtureOffline()
    client.connect()
    client.recoveryReady()
    client.startNewTurn(token: engine.currentTurnToken)
    client.fixtureDrainWrites()
    engine.audioCapture.fixtureSpokenCapture(seconds: 1)
    engine.sessionQueue.sync {
      engine.runTurnPipeline(keyUpTime: ProcessInfo.processInfo.systemUptime)
    }
    drain(engine)
    addTeardownBlock {
      engine.stop()
      engine.sessionQueue.sync {}
      try? FileManager.default.removeItem(at: directory)
    }
    return engine
  }

  private func drain(_ engine: DictationEngine) {
    for _ in 0..<5 {
      engine.liveClient?.fixtureDrainWrites()
      engine.sessionQueue.sync {}
    }
  }

  private func answerLive(_ engine: DictationEngine) {
    engine.liveClient?.fixtureMessage([
      "inputTranscription": ["text": "Words."], "turnComplete": true,
    ])
    drain(engine)
  }

  func testPriceChangeDoesNotRepriceUsageAcrossRetirementAndInsertion() throws {
    for smart in [true, false] {
      for duringCleanup in [true, false] {
        var finishCleanup: ((PostProcessingResult) -> Void)?
        let engine = committedEngine(
          configure: {
            $0.smartTranscription = smart
            $0.postProcessEnabled = true
            $0.postProcessTimeoutMs = 60_000
          },
          cleanup: { _, _, _, _, completion in
            finishCleanup = completion
            return CancellableRequest()
          })
        let client = try XCTUnwrap(engine.liveClient)
        let history = try XCTUnwrap(engine.history)
        let epoch = client.fixtureConnectionID
        answerLive(engine)
        client.settleQueue.sync {}
        XCTAssertEqual(client.fixtureConnectionID != epoch, smart)
        var changed = engine.config
        changed.liveInputPricePer1M = 100
        changed.liveOutputPricePer1M = 200
        engine.applyHotSettings(from: changed)
        if duringCleanup { client.fixtureServerMessage(usage(1_000, 100), epoch: epoch) }
        let finish = try XCTUnwrap(finishCleanup)
        finish(
          PostProcessingResult(
            text: "Clean words.",
            metrics: PostProcessingMetrics(status: "completed", costUSD: 0.002)))
        drain(engine)
        if !duringCleanup {
          history.queue.sync {}
          client.fixtureServerMessage(usage(1_000, 100), epoch: epoch)
        }
        let rows = try history.fixtureUsage(text: "Clean words.")
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(try XCTUnwrap(rows.first?.transcriptionCost), 0.003, accuracy: 1e-12)
        XCTAssertEqual(try XCTUnwrap(rows.first?.totalCost), 0.005, accuracy: 1e-12)
      }
    }
  }

  func testReplacingClientDrainsOnlyUsageIntoOriginalHistory() throws {
    let engine = committedEngine()
    let old = try XCTUnwrap(engine.liveClient)
    let history = try XCTUnwrap(engine.history)
    let epoch = old.fixtureConnectionID
    answerLive(engine)
    var changed = engine.config
    changed.chunkMs += 10
    changed.enableLiveWebSocket = false
    engine.applyLiveConfiguration(changed)
    engine.sessionQueue.sync {}
    XCTAssertFalse(engine.history === history)
    XCTAssertEqual(old.socketStateAtKeydown.state, "closed")
    old.fixtureServerMessage(usage(1_000, 100), epoch: epoch)
    let row = try XCTUnwrap(history.fixtureUsage(text: "Words.").first)
    XCTAssertEqual(try XCTUnwrap(row.transcriptionCost), 0.003, accuracy: 1e-12)
    old.connect()
    XCTAssertEqual(old.socketStateAtKeydown.state, "closed")
  }

  func testStopFlushesPendingRetiredCleanupImmediately() throws {
    let engine = committedEngine()
    let old = try XCTUnwrap(engine.liveClient)
    let history = try XCTUnwrap(engine.history)
    let epoch = old.fixtureConnectionID
    answerLive(engine)
    var changed = engine.config
    changed.chunkMs += 10
    changed.enableLiveWebSocket = false
    engine.applyLiveConfiguration(changed)
    engine.sessionQueue.sync {}
    // Stopping before the 0.75 s grace window closes the retired client and old history at once.
    var trailingReported = false
    old.onTrailingUsageUpdate = { _, _, _ in trailingReported = true }
    engine.stop()
    engine.sessionQueue.sync {}
    old.fixtureServerMessage(usage(1_000, 100), epoch: epoch)
    XCTAssertEqual(old.socketStateAtKeydown.state, "closed")
    XCTAssertFalse(trailingReported)
    history.queue.sync { XCTAssertNil(history.db) }
  }

  func testUsageAfterTheRowIsRecordedReplacesItsEstimate() throws {
    let engine = committedEngine()
    let history = try XCTUnwrap(engine.history)
    answerLive(engine)
    let estimated = try XCTUnwrap(history.fixtureUsage(text: "Words.").first)
    XCTAssertFalse(estimated.metered)
    XCTAssertNil(estimated.input)
    engine.liveClient?.fixtureServerMessage(usage(1_000, 100))
    let rows = try history.fixtureUsage(text: "Words.")
    XCTAssertEqual(rows.count, 1)
    XCTAssertEqual(rows.first?.input, 1_000)
    XCTAssertEqual(rows.first?.output, 100)
    XCTAssertEqual(rows.first?.metered, true)
    // 1,000 input tokens at $2 and 100 output tokens at $10 per million: the live prices.
    XCTAssertEqual(try XCTUnwrap(rows.first?.transcriptionCost), 0.003, accuracy: 1e-12)
    XCTAssertEqual(try XCTUnwrap(rows.first?.totalCost), 0.003, accuracy: 1e-12)
  }

  func testUsageDuringCleanupWaitsForTheRow() throws {
    var finishCleanup: ((PostProcessingResult) -> Void)?
    let engine = committedEngine(
      configure: {
        $0.postProcessEnabled = true
        $0.postProcessTimeoutMs = 60_000
      },
      cleanup: { _, _, _, _, completion in
        finishCleanup = completion
        return CancellableRequest()
      })
    answerLive(engine)
    engine.liveClient?.fixtureServerMessage(usage(1_000, 100))
    engine.history?.queue.sync { XCTAssertNil(engine.history?.db, "no row exists yet") }
    let finish = try XCTUnwrap(finishCleanup)
    finish(
      PostProcessingResult(
        text: "Clean words.", metrics: PostProcessingMetrics(status: "completed", costUSD: 0.002)))
    drain(engine)
    let rows = try XCTUnwrap(engine.history).fixtureUsage(text: "Clean words.")
    XCTAssertEqual(rows.count, 1)
    XCTAssertEqual(rows.first?.input, 1_000)
    XCTAssertEqual(rows.first?.output, 100)
    XCTAssertEqual(rows.first?.metered, true)
    XCTAssertEqual(rows.first?.cleanupCost, 0.002)
    XCTAssertEqual(try XCTUnwrap(rows.first?.transcriptionCost), 0.003, accuracy: 1e-12)
    XCTAssertEqual(try XCTUnwrap(rows.first?.totalCost), 0.005, accuracy: 1e-12)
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
