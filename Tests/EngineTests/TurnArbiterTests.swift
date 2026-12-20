// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AppKit
import Foundation
import XCTest

@testable import TokEngine

/// The live and backup routes through the real pipeline, with both services replaced.
final class TurnArbiterTests: XCTestCase {
  private var restCalls: [(DictationEngine.RestResult) -> Void] = []
  private var pasted: [String] = []
  private var log: [String] = []

  private func makeEngine(
    live: Bool = true, ready: Bool = true, restModel: String = "gemini-fixture-flash",
    fallbackTimeout: Double = 30
  ) -> (engine: DictationEngine, recorder: EngineEventRecorder) {
    var config = EngineConfiguration()
    config.geminiApiKey = "fixture-key"
    config.geminiModel = restModel
    config.enableLiveWebSocket = live
    config.restFallbackTimeout = fallbackTimeout
    config.showHUD = false
    config.soundFeedback = false
    config.duckAudio = false
    config.learnCorrections = false
    config.historyEnabled = false
    config.postRollMs = 0
    config.micIdleTimeoutSec = 0
    config.keepMicrophoneWarm = true
    let engine = DictationEngine(
      config: config, delivery: .sink { [weak self] in self?.pasted.append($0) })
    let recorder = EngineEventRecorder()
    engine.delegate = recorder
    engine.restTranscribe = { [weak self] _, completion in
      self?.log.append("rest")
      self?.restCalls.append(completion)
      return CancellableRequest()
    }
    if let client = engine.liveClient {
      client.fixtureOffline()
      client.connect()
      if ready {
        client.recoveryReady()
        client.startNewTurn(token: engine.currentTurnToken)
        client.fixtureDrainWrites()
      }
    }
    return (engine, recorder)
  }

  private func runTurn(_ engine: DictationEngine, seconds: Double) {
    engine.audioCapture.fixtureSpokenCapture(seconds: seconds)
    engine.processingLock.lock()
    engine.isProcessing = true
    engine.processingLock.unlock()
    engine.sessionQueue.sync {
      engine.runTurnPipeline(keyUpTime: ProcessInfo.processInfo.systemUptime)
    }
    engine.drainRest()
  }

  private func answerRest(
    _ engine: DictationEngine, _ index: Int, _ result: DictationEngine.RestResult
  ) {
    guard restCalls.indices.contains(index) else { return XCTFail("REST call \(index) not made") }
    restCalls[index](result)
    drain(engine)
  }

  private func drain(_ engine: DictationEngine) {
    for _ in 0..<5 {
      engine.liveClient?.fixtureDrainWrites()
      engine.drainRest()
    }
  }

  private func outcomes(_ recorder: EngineEventRecorder) -> [String] {
    recorder.events.compactMap {
      if case .turnSettled(let record) = $0 { return record.outcome }
      return nil
    }
  }

  private let empty = DictationEngine.RestResult.success(
    (text: "", latencyMs: 1, inputTokens: nil, outputTokens: nil))
  private func text(_ value: String) -> DictationEngine.RestResult {
    .success((text: value, latencyMs: 1, inputTokens: 10, outputTokens: 2))
  }

  func testTheCommitLeavesBeforeTheHedgeIsEncoded() {
    let (engine, _) = makeEngine()
    let client = engine.liveClient!
    engine.restTranscribe = { [weak self] _, completion in
      client.fixtureDrainWrites()
      self?.log.append(client.isCommitting ? "rest_after_commit" : "rest_before_commit")
      self?.restCalls.append(completion)
      return CancellableRequest()
    }
    runTurn(engine, seconds: 2.5)
    XCTAssertEqual(log, ["rest_after_commit"])
    engine.stop()
  }

  func testACancelBeforeTheUploadStartsSendsNothing() {
    let (engine, recorder) = makeEngine(live: false)
    let held = DispatchSemaphore(value: 0)
    engine.restQueue.async { held.wait() }
    engine.audioCapture.fixtureSpokenCapture(seconds: 1)
    engine.processingLock.withLock { engine.isProcessing = true }
    engine.sessionQueue.sync {
      engine.runTurnPipeline(keyUpTime: ProcessInfo.processInfo.systemUptime)
      XCTAssertNotNil(engine.pendingRestRequest, "a cancel has something to stop at once")
      engine.cancelTurn(source: "escape")
    }
    held.signal()
    engine.drainRest()
    XCTAssertEqual(log, [], "cancelled audio never leaves this Mac")
    engine.sessionQueue.sync { XCTAssertNil(engine.turnRestAudio) }
    XCTAssertEqual(outcomes(recorder), ["cancelled"])
    engine.stop()
  }

  func testACancelDuringTheHandoffStopsTheRealRequest() {
    let (engine, _) = makeEngine(live: false)
    let request = CancellableRequest()
    engine.restTranscribe = { _, _ in
      // The turn is cancelled after the service was called and before the engine knows the call.
      engine.sessionQueue.sync { engine.cancelTurn(source: "escape") }
      return request
    }
    runTurn(engine, seconds: 1)
    XCTAssertTrue(request.isCancelled)
    engine.sessionQueue.sync { XCTAssertNil(engine.pendingRestRequest) }
    engine.stop()
  }

  func testEncodingALongClipDoesNotHoldUpTheLiveResult() {
    let (engine, recorder) = makeEngine()
    let held = DispatchSemaphore(value: 0)
    engine.restQueue.async { held.wait() }
    engine.audioCapture.fixtureSpokenCapture(seconds: 2.5)
    engine.processingLock.withLock { engine.isProcessing = true }
    engine.sessionQueue.sync {
      engine.runTurnPipeline(keyUpTime: ProcessInfo.processInfo.systemUptime)
    }
    for _ in 0..<5 {
      engine.liveClient?.fixtureDrainWrites()
      engine.sessionQueue.sync {}
    }
    engine.liveClient?.fixtureMessage([
      "inputTranscription": ["text": "Live words."], "turnComplete": true,
    ])
    for _ in 0..<5 {
      engine.liveClient?.fixtureDrainWrites()
      engine.sessionQueue.sync {}
    }
    XCTAssertEqual(outcomes(recorder), ["success"])
    held.signal()
    engine.drainRest()
    XCTAssertEqual(log, [], "the hedge that lost was never sent")
    engine.stop()
  }

  func testDirectRestDiscardsQueuedLiveAudioBeforeHandshakeCompletes() throws {
    // Start with a cold handshake. Abandoning a ready turn can promote a standby
    // connection, which is allowed to commit behind its pending handshake.
    let (engine, recorder) = makeEngine(ready: false)
    defer { engine.stop() }
    let client = try XCTUnwrap(engine.liveClient)
    let epoch = client.fixtureConnectionID
    client.writeTransport = { _, _, _ in XCTFail("exclusive REST must not send live audio") }
    client.startNewTurn(token: engine.currentTurnToken)
    client.sendAudioChunk(Data([1, 0]))
    XCTAssertGreaterThan(client.recoveryPending, 0)
    XCTAssertFalse(client.canCommitTurn)
    runTurn(engine, seconds: 1)
    XCTAssertEqual(client.recoveryPending, 0)
    client.recoveryReady()
    drain(engine)
    answerRest(engine, 0, text("REST only"))
    XCTAssertEqual(outcomes(recorder), ["success"])
    XCTAssertEqual(client.fixtureConnectionID, epoch)
  }

  func testForeignMinusTwoAfterEmptyHedgeStillRetries() throws {
    let (engine, _) = makeEngine()
    defer { engine.stop() }
    runTurn(engine, seconds: 2.5)
    drain(engine)
    answerRest(engine, 0, empty)
    let client = try XCTUnwrap(engine.liveClient)
    client.connectionFailed(
      epoch: client.fixtureConnectionID, error: NSError(domain: "fixture", code: -2))
    drain(engine)
    XCTAssertEqual(restCalls.count, 2)
    answerRest(engine, 1, text("Resent"))
    XCTAssertEqual(pasted.count, 1)
  }

  func testAnEmptyHedgeDoesNotEndAViableLiveTurn() {
    let (engine, recorder) = makeEngine()
    runTurn(engine, seconds: 2.5)
    drain(engine)
    answerRest(engine, 0, empty)
    XCTAssertFalse(engine.turnSettled)
    XCTAssertEqual(restCalls.count, 1, "no re-send while the live route can answer")
    engine.liveClient?.fixtureMessage([
      "inputTranscription": ["text": "Live words."], "turnComplete": true,
    ])
    drain(engine)
    XCTAssertEqual(pasted.count, 1)
    XCTAssertTrue(pasted.first?.hasPrefix("Live words.") == true)
    XCTAssertEqual(outcomes(recorder), ["success"])
    engine.stop()
  }

  func testALiveFailureAfterAnEmptyHedgeResendsOnce() {
    let (engine, recorder) = makeEngine()
    runTurn(engine, seconds: 2.5)
    drain(engine)
    answerRest(engine, 0, empty)
    engine.liveClient?.recoveryConnectionFailure()
    drain(engine)
    XCTAssertEqual(restCalls.count, 2)
    XCTAssertFalse(engine.turnSettled)
    answerRest(engine, 1, empty)
    XCTAssertEqual(restCalls.count, 2)
    XCTAssertEqual(outcomes(recorder), ["empty"])
    engine.stop()
  }

  func testALiveFailureAfterAnEmptyTranscribeHedgeSettlesEmpty() {
    let (engine, recorder) = makeEngine(restModel: "gemini-3.5-transcribe")
    runTurn(engine, seconds: 2.5)
    drain(engine)
    answerRest(engine, 0, empty)
    engine.liveClient?.recoveryConnectionFailure()
    drain(engine)
    XCTAssertEqual(restCalls.count, 1)
    XCTAssertEqual(outcomes(recorder), ["empty"])
    engine.stop()
  }

  func testDirectRestResendsAnEmptyAnswerOnceExceptForTranscribeModels() {
    let (general, generalRecorder) = makeEngine(live: false)
    runTurn(general, seconds: 1)
    answerRest(general, 0, empty)
    XCTAssertEqual(restCalls.count, 2)
    answerRest(general, 1, text("Second try."))
    XCTAssertEqual(outcomes(generalRecorder), ["success"])
    general.stop()
    restCalls = []
    let (dedicated, dedicatedRecorder) = makeEngine(live: false, restModel: "gemini-3.5-transcribe")
    runTurn(dedicated, seconds: 1)
    answerRest(dedicated, 0, empty)
    XCTAssertEqual(restCalls.count, 1)
    XCTAssertEqual(outcomes(dedicatedRecorder), ["empty"])
    dedicated.stop()
  }

  func testTheDeadlineReportsAnEmptyAnswerAsNoSpeech() {
    let (engine, recorder) = makeEngine()
    runTurn(engine, seconds: 2.5)
    drain(engine)
    answerRest(engine, 0, empty)
    engine.sessionQueue.sync { engine.settleAtDeadline(turnId: 1, duration: 2.5) }
    XCTAssertEqual(outcomes(recorder), ["empty"])
    engine.stop()
  }

  func testTheDeadlineStillReportsAnError() {
    for error in [nil, NSError(domain: "fixture", code: 9)] {
      let (engine, recorder) = makeEngine()
      runTurn(engine, seconds: 1)
      engine.sessionQueue.sync {
        engine.restReturnedEmpty = error != nil
        engine.lastRestError = error
        engine.settleAtDeadline(turnId: 1, duration: 1)
      }
      XCTAssertEqual(outcomes(recorder), ["error"])
      engine.stop()
    }
  }

  func testASettledTurnKeepsNoAudio() {
    let (engine, _) = makeEngine(live: false)
    runTurn(engine, seconds: 1)
    engine.sessionQueue.sync { XCTAssertNotNil(engine.turnRestAudio) }
    answerRest(engine, 0, text("Words."))
    engine.sessionQueue.sync { XCTAssertNil(engine.turnRestAudio) }
    XCTAssertTrue(engine.audioCapture.recordedPCMData.isEmpty)
    engine.stop()
  }

  func testTheReleaseCueWaitsForTheRecordingToEnd() {
    var config = EngineConfiguration()
    config.enableLiveWebSocket = false
    config.historyEnabled = false
    config.learnCorrections = false
    config.soundFeedback = true
    config.releaseSound = true
    config.duckAudio = false
    config.postRollMs = 0
    config.keepMicrophoneWarm = true
    config.micIdleTimeoutSec = 0
    let engine = DictationEngine(config: config, delivery: .sink { _ in })
    var recordingAtCue: [Bool] = []
    engine.playReleaseSound = { _ in recordingAtCue.append(engine.audioCapture.isRecording) }
    // A click too short to transcribe: the cue still acknowledges the release.
    engine.audioCapture.fixtureRejectedCapture(silent: false)
    engine.sessionQueue.sync {
      engine.runTurnPipeline(keyUpTime: ProcessInfo.processInfo.systemUptime)
    }
    XCTAssertEqual(recordingAtCue, [false])
    XCTAssertTrue(engine.audioCapture.recordedPCMData.isEmpty)
    engine.stop()
  }

  func testAClipThatWasNeverMeasuredStaysOnTheMac() throws {
    var config = EngineConfiguration()
    config.enableLiveWebSocket = false
    config.historyEnabled = false
    config.soundFeedback = false
    config.duckAudio = false
    config.keepMicrophoneWarm = true
    config.micIdleTimeoutSec = 0
    // Refused before any request, so even a wrong answer here sends nothing.
    config.geminiModel = "a..b"
    let engine = DictationEngine(config: config, delivery: .sink { _ in })
    let recorder = EngineEventRecorder()
    engine.delegate = recorder
    let capture = CapturedAudio(
      pcmData: Data(count: 64_000), duration: 2, chunkCount: 20, capturedBytes: 64_000,
      peakDb: nil, speechFrames: 100, interrupted: false,
      finalize: CaptureFinalizeStats(
        exit: "none", drainMs: 0, trailWaitMs: 0, bankedQuietMs: 0, quietResets: 0,
        trailPeakDb: nil, noiseFloorDb: nil, quietThresholdDb: nil))
    engine.sessionQueue.sync {
      engine.isProcessing = true
      engine.finishTurn(capture, startTime: ProcessInfo.processInfo.systemUptime)
      XCTAssertNil(engine.restAttemptStart, "no transcription was attempted")
    }
    XCTAssertFalse(engine.isProcessing)
    let records = recorder.events.compactMap { event -> TurnRecord? in
      if case .turnSettled(let record) = event { return record }
      return nil
    }
    XCTAssertEqual(records.map(\.outcome), ["empty"])
    XCTAssertNil(try XCTUnwrap(records.first).peakDb)
    engine.stop()
  }

  func testWakeAndScreenLockParkUntilStopRemovesTheObservers() {
    let (engine, _) = makeEngine()
    let client = engine.liveClient!
    client.disconnect()
    client.abandonTurn()
    // Plain centers: the real ones would reach other apps on this Mac.
    let workspace = NotificationCenter()
    let distributed = NotificationCenter()
    engine.registerPowerObservers(workspace: workspace, distributed: distributed)
    var kinds: [String] = []
    client.onConnectionEvent = { kind, _, _ in kinds.append(kind) }
    client.connect()
    distributed.post(name: Notification.Name("com.apple.screenIsLocked"), object: nil)
    XCTAssertEqual(client.socketStateAtKeydown.state, "parked")
    client.wakeIfParked()
    workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
    XCTAssertEqual(client.socketStateAtKeydown.state, "parked")
    XCTAssertEqual(
      kinds, ["connect_reconnect", "closed_by_client", "connect_wake", "closed_by_client"],
      "neither notification opens a connection")
    client.wakeIfParked()
    engine.stop()
    engine.sessionQueue.sync {}
    let events = kinds
    workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
    distributed.post(name: Notification.Name("com.apple.screenIsLocked"), object: nil)
    XCTAssertEqual(kinds, events)
    XCTAssertEqual(client.socketStateAtKeydown.state, "closed")
  }

  func testCancelledScopePreventsRestRequestAndPropagatesToChildren() {
    // Cancelling before GeminiRestClient.perform never starts a network request.
    let cancelledScope = CancellableRequest()
    cancelledScope.cancel()
    let returned = GeminiRestClient.transcribe(
      audio: (Data([0, 1, 2, 3]), "audio/wav"), apiKey: "fixture-key",
      model: "gemini-fixture-flash", scope: cancelledScope
    ) { _ in
      XCTFail("cancelled scope must not complete or start a request")
    }
    XCTAssertTrue(returned === cancelledScope)
    XCTAssertTrue(cancelledScope.isCancelled)

    // Cancelling a parent scope cancels attached children, and late children cancel immediately.
    let parent = CancellableRequest()
    let child = CancellableRequest()
    parent.attach(parent)
    parent.attach(child)
    XCTAssertFalse(child.isCancelled)
    parent.cancel()
    XCTAssertTrue(child.isCancelled)
    let lateChild = CancellableRequest()
    parent.attach(lateChild)
    XCTAssertTrue(lateChild.isCancelled)

    // Cancelling during injected restTranscribe handoff cancels the child synchronously on restQueue.
    let (engine, _) = makeEngine(live: false)
    defer { engine.stop() }
    let request = CancellableRequest()
    engine.restTranscribe = { _, _ in
      engine.sessionQueue.sync { engine.cancelTurn(source: "escape") }
      return request
    }
    engine.audioCapture.fixtureSpokenCapture(seconds: 1)
    engine.processingLock.withLock { engine.isProcessing = true }
    engine.sessionQueue.sync {
      engine.runTurnPipeline(keyUpTime: ProcessInfo.processInfo.systemUptime)
    }
    engine.restQueue.sync {}
    XCTAssertTrue(request.isCancelled)
    engine.sessionQueue.sync { XCTAssertNil(engine.pendingRestRequest) }
  }

  func testProductionRestPathUsesGateAsScopeAndSkipsUploadOnCancel() {
    let (engine, recorder) = makeEngine(live: false)
    defer { engine.stop() }
    engine.restTranscribe = nil
    let held = DispatchSemaphore(value: 0)
    engine.restQueue.async { held.wait() }
    engine.audioCapture.fixtureSpokenCapture(seconds: 1)
    engine.processingLock.withLock { engine.isProcessing = true }
    var gate: CancellableRequest?
    engine.sessionQueue.sync {
      engine.runTurnPipeline(keyUpTime: ProcessInfo.processInfo.systemUptime)
      gate = engine.pendingRestRequest
      XCTAssertNotNil(gate)
      engine.cancelTurn(source: "escape")
    }
    XCTAssertTrue(gate?.isCancelled == true)
    held.signal()
    engine.drainRest()
    XCTAssertEqual(outcomes(recorder), ["cancelled"])
    engine.sessionQueue.sync { XCTAssertNil(engine.pendingRestRequest) }
  }

  func testStaleRejectedTurnDoesNotOverwriteNewListeningTurn() {
    for silent in [false, true] {
      let (engine, recorder) = makeEngine(live: false)
      defer { engine.stop() }
      var delayedUI: (() -> Void)?
      engine.scheduleRejectedTurnUI = { delayedUI = $0 }

      // Turn 1 starts at generation 1 and is rejected before its UI callback executes.
      engine.captureGeneration = 1
      engine.sessionQueue.sync {
        engine.turn = TurnContext(
          turnID: 1, target: nil, configuration: engine.config, settings: engine.hot,
          liveClient: nil, keyDownUptime: ProcessInfo.processInfo.systemUptime)
        engine.audioCapture.fixtureRejectedCapture(silent: silent)
        engine.processingLock.withLock { engine.isProcessing = true }
        engine.runTurnPipeline(keyUpTime: ProcessInfo.processInfo.systemUptime)
      }
      XCTAssertNotNil(delayedUI)
      XCTAssertFalse(engine.processingLock.withLock { engine.isProcessing })

      // Turn 2 starts synchronously on a warm mic, advancing captureGeneration and emitting .listening.
      engine.captureGeneration = 2
      engine.delegate?.engineDidEmit(.listening(lockAfter: nil))
      let eventsBefore = recorder.events.count

      delayedUI?()

      let emittedAfter = Array(recorder.events.dropFirst(eventsBefore))
      XCTAssertTrue(
        emittedAfter.isEmpty,
        "stale rejected turn (silent=\(silent)) must not emit over a new listening turn: \(emittedAfter)"
      )
    }

    // Matching generation still emits the rejection event.
    let (engine, recorder) = makeEngine(live: false)
    defer { engine.stop() }
    var delayedUI: (() -> Void)?
    engine.scheduleRejectedTurnUI = { delayedUI = $0 }
    engine.captureGeneration = 3
    engine.sessionQueue.sync {
      engine.turn = TurnContext(
        turnID: 3, target: nil, configuration: engine.config, settings: engine.hot,
        liveClient: nil, keyDownUptime: ProcessInfo.processInfo.systemUptime)
      engine.audioCapture.fixtureRejectedCapture(silent: false)
      engine.processingLock.withLock { engine.isProcessing = true }
      engine.runTurnPipeline(keyUpTime: ProcessInfo.processInfo.systemUptime)
    }
    let eventsBefore = recorder.events.count
    delayedUI?()
    let emittedAfter = Array(recorder.events.dropFirst(eventsBefore))
    if case .hidden = emittedAfter.first {
      // Expected (.hidden may be followed by .microphoneReleased from scheduleMicIdleRelease).
    } else {
      XCTFail("expected .hidden first for matching generation, got \(emittedAfter)")
    }
  }
}
