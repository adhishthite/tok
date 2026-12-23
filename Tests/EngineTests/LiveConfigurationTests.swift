// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import XCTest

@testable import TokEngine

/// Settings applied between turns, and the turn that is finishing meanwhile. No test opens a
/// microphone or a connection.
final class LiveConfigurationTests: XCTestCase {
  private var directory: URL!

  override func setUp() {
    directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  }

  override func tearDown() {
    try? FileManager.default.removeItem(at: directory)
  }

  private func configuration() -> EngineConfiguration {
    var config = EngineConfiguration()
    config.geminiApiKey = "fixture-key"
    config.historyDbPath = directory.appendingPathComponent("history.db").path
    config.soundFeedback = false
    config.duckAudio = false
    config.postRollMs = 0
    config.micIdleTimeoutSec = 0
    config.keepMicrophoneWarm = true
    return config
  }

  private func makeEngine(
    _ config: EngineConfiguration
  ) -> (engine: DictationEngine, recorder: EngineEventRecorder) {
    let engine = DictationEngine(config: config, delivery: .sink { _ in })
    let recorder = EngineEventRecorder()
    engine.delegate = recorder
    engine.liveClient?.fixtureOffline()
    engine.makeLiveClient = { configuration in
      let client = DictationEngine.liveClient(for: configuration)
      client?.fixtureOffline()
      return client
    }
    engine.restTranscribe = { _, _ in CancellableRequest() }
    addTeardownBlock {
      engine.stop()
      engine.sessionQueue.sync {}
    }
    return (engine, recorder)
  }

  private func setBusy(_ engine: DictationEngine, _ busy: Bool) {
    engine.processingLock.lock()
    engine.isProcessing = busy
    engine.processingLock.unlock()
  }

  private func isBusy(_ engine: DictationEngine) -> Bool {
    engine.processingLock.lock()
    defer { engine.processingLock.unlock() }
    return engine.isProcessing
  }

  private func drain(_ engine: DictationEngine) {
    for _ in 0..<3 {
      engine.sessionQueue.sync {}
      let ran = expectation(description: "main queue ran")
      DispatchQueue.main.async { ran.fulfill() }
      wait(for: [ran], timeout: 10)
    }
  }

  private func outcomes(_ recorder: EngineEventRecorder) -> [String] {
    recorder.events.compactMap {
      if case .turnSettled(let record) = $0 { return record.outcome }
      return nil
    }
  }

  // MARK: - Swapping the live client

  func testSetupRejectionWhileBusyDoesNotEndTheTurnOrApplyPendingSettings() throws {
    var config = configuration()
    let (engine, recorder) = makeEngine(config)
    engine.pipelineStarted = true
    engine.applyLiveConfiguration(config)
    let client = try XCTUnwrap(engine.liveClient)
    setBusy(engine, true)
    config.vadMode = "auto"
    engine.applyLiveConfiguration(config)
    for _ in 0..<2 {
      client.fixtureServerClose(code: .invalidFramePayloadData, reason: "Invalid argument")
    }
    drain(engine)
    XCTAssertTrue(isBusy(engine))
    XCTAssertTrue(engine.liveClient === client)
    XCTAssertFalse(
      recorder.events.contains {
        if case .failure = $0 { return true }
        return false
      })
    XCTAssertTrue(
      recorder.events.contains {
        if case .processingStatus = $0 { return true }
        return false
      })
    engine.sessionQueue.sync {
      engine.settle(turnId: 0, route: "REST", outcome: .empty(audioDuration: 1))
    }
    drain(engine)
    XCTAssertEqual(engine.config.vadMode, "auto")
  }

  func testAnIdleEngineSwapsTheClientAndLeavesTheMicrophoneAlone() throws {
    var config = configuration()
    let (engine, _) = makeEngine(config)
    var hardwareCalls = 0
    engine.audioCapture.lifecycle = MicrophoneLifecycle(
      rebuild: {
        hardwareCalls += 1
        return true
      }, stop: { hardwareCalls += 1 }, running: { true }, interrupted: { _ in })
    engine.pipelineStarted = true
    let old = try XCTUnwrap(engine.liveClient)
    let history = engine.history
    config.languageCodes = ["fr-FR"]
    engine.applyLiveConfiguration(config)

    let new = try XCTUnwrap(engine.liveClient)
    XCTAssertFalse(new === old)
    XCTAssertEqual(new.languageCodes, ["fr-FR"])
    XCTAssertEqual(engine.config.languageCodes, ["fr-FR"])
    XCTAssertEqual(new.socketStateAtKeydown.state, "connecting")
    XCTAssertTrue(engine.history === history, "languages are not stamped on rows")
    engine.sessionQueue.sync { XCTAssertTrue(engine.turn.liveClient === new) }
    old.connect()
    XCTAssertEqual(old.socketStateAtKeydown.state, "closed", "a replaced client stays shut down")
    engine.audioCapture.lifecycle.queue.sync { XCTAssertEqual(hardwareCalls, 0) }
  }

  func testAStreamingChangeMovesToAStoreThatStampsIt() throws {
    var config = configuration()
    let (engine, _) = makeEngine(config)
    let old = try XCTUnwrap(engine.history)
    config.chunkMs = 200
    config.silenceFlushMs = 50
    engine.applyLiveConfiguration(config)
    let new = try XCTUnwrap(engine.history)
    XCTAssertFalse(new === old)
    XCTAssertEqual(new.chunkMs, 200)
    XCTAssertEqual(new.silenceFlushMs, 50)

    // The capture engine uses the new silence length on the next turn.
    engine.audioCapture.fixtureSpokenCapture(seconds: 1)
    let capture = engine.stopCapture(for: engine.turn)
    XCTAssertEqual(capture.pcmData.count, 32_000 + 50 * 32)
  }

  func testTheLiveRouteCanBeTurnedOffAndOnAgain() {
    var config = configuration()
    let (engine, _) = makeEngine(config)
    config.enableLiveWebSocket = false
    engine.applyLiveConfiguration(config)
    XCTAssertNil(engine.liveClient)
    config.enableLiveWebSocket = true
    engine.applyLiveConfiguration(config)
    XCTAssertNotNil(engine.liveClient)
  }

  func testAChangeDuringATurnWaitsForItToEnd() throws {
    var config = configuration()
    let (engine, recorder) = makeEngine(config)
    let old = try XCTUnwrap(engine.liveClient)
    setBusy(engine, true)
    config.vadMode = "auto"
    engine.applyLiveConfiguration(config)
    config.languageCodes = ["fr-FR"]
    engine.applyLiveConfiguration(config)
    drain(engine)
    XCTAssertTrue(engine.liveClient === old)
    engine.sessionQueue.sync {
      XCTAssertTrue(engine.turn.liveClient === old)
      engine.settle(turnId: 0, route: "WS", outcome: .empty(audioDuration: 1))
    }
    drain(engine)
    XCTAssertEqual(outcomes(recorder), ["empty"])
    XCTAssertFalse(engine.liveClient === old)
    XCTAssertEqual(engine.config.vadMode, "auto")
    XCTAssertEqual(engine.config.languageCodes, ["fr-FR"], "the last change wins")
  }

  func testAStoppedEngineIgnoresAChange() throws {
    var config = configuration()
    let (engine, _) = makeEngine(config)
    let client = try XCTUnwrap(engine.liveClient)
    engine.stop()
    config.vadMode = "auto"
    engine.applyLiveConfiguration(config)
    XCTAssertTrue(engine.liveClient === client)
  }

  func testReadersRaceTheSwapSafely() {
    var config = configuration()
    let (engine, _) = makeEngine(config)
    let lock = NSLock()
    var finished = false
    let readers = DispatchGroup()
    for _ in 0..<4 {
      DispatchQueue.global().async(group: readers) {
        while true {
          lock.lock()
          let stop = finished
          lock.unlock()
          if stop { return }
          engine.liveClient?.sendAudioChunk(Data(count: 64))
          _ = engine.isLiveReady
          _ = engine.config.languageCodes.count + (engine.history?.chunkMs ?? 0)
        }
      }
    }
    for index in 1...40 {
      config.chunkMs = 100 + index
      config.languageCodes = ["en-\(index)"]
      engine.applyLiveConfiguration(config)
    }
    lock.lock()
    finished = true
    lock.unlock()
    XCTAssertEqual(readers.wait(timeout: .now() + 30), .success)
    XCTAssertEqual(engine.config.chunkMs, 140)
    XCTAssertEqual(engine.liveClient?.languageCodes, ["en-40"])
  }

  // MARK: - Refused presses

  func testAPressDuringProcessingIsCounted() {
    var config = configuration()
    config.enableLiveWebSocket = false
    config.historyEnabled = false
    let (engine, recorder) = makeEngine(config)
    XCTAssertEqual(engine.busyPressCount, 0)
    // Ends a hold, so the presses below land inside the bounce window.
    engine.audioCapture.fixtureSpokenCapture(seconds: 1)
    engine.discardCapture(record: false, announce: false)
    drain(engine)
    setBusy(engine, true)
    engine.harnessKeyDown()
    engine.harnessKeyDown()
    XCTAssertEqual(engine.busyPressCount, 2)
    drain(engine)
    Log.flush()
    XCTAssertTrue(isBusy(engine), "a bounce does not cancel the turn")
    XCTAssertTrue(
      recorder.events.contains {
        if case .diagnostic(let line) = $0 {
          return line.contains("busy_press count=2 action=wait since_key_up_ms=")
        }
        return false
      })
  }

  // MARK: - Finishing a capture off the session queue

  private func finalizing(
    afterSuccess: Bool = false
  ) -> (engine: DictationEngine, recorder: EngineEventRecorder) {
    var config = configuration()
    config.enableLiveWebSocket = false
    config.historyEnabled = false
    // A wait no test sits through: only a cancel or a stop can end it in time.
    config.postRollMs = 60_000
    config.postRollMaxMs = 60_000
    let (engine, recorder) = makeEngine(config)
    if afterSuccess {
      engine.sessionQueue.sync {
        engine.settle(
          turnId: 0, route: "REST",
          outcome: .success(
            text: "Words.", transport: "fixture", firstTokenMs: 0, roundtripMs: 1,
            audioDuration: 1, keyUpTime: ProcessInfo.processInfo.systemUptime,
            captureFinalizeMs: 1, fallbackReason: nil, isLiveRoute: false, inputTokens: 1,
            outputTokens: 1))
      }
      drain(engine)
    }
    engine.audioCapture.fixtureSpokenCapture(seconds: 1)
    setBusy(engine, true)
    engine.sessionQueue.async {
      engine.finalizeTurn(
        engine.turn.finishing("release", releaseUptime: ProcessInfo.processInfo.systemUptime))
    }
    return (engine, recorder)
  }

  func testACancelDuringTheTrailingCaptureDoesNotWaitForIt() {
    let (engine, recorder) = finalizing()
    engine.sessionQueue.sync {}
    XCTAssertTrue(isBusy(engine), "the recording still belongs to the turn")
    engine.sessionQueue.sync {
      engine.cancelTurn(source: "escape")
      engine.cancelTurn(source: "escape")
    }
    let idle = XCTNSPredicateExpectation(
      predicate: NSPredicate { _, _ in !self.isBusy(engine) }, object: nil)
    wait(for: [idle], timeout: 20)
    drain(engine)
    XCTAssertEqual(outcomes(recorder), ["cancelled"])
    let cancels = recorder.events.filter {
      if case .cancelled = $0 { return true }
      return false
    }
    XCTAssertEqual(cancels.count, 1)
    XCTAssertTrue(engine.audioCapture.recordedPCMData.isEmpty)
    engine.sessionQueue.sync { XCTAssertNil(engine.pendingRestRequest) }
  }

  /// The turn before it delivered text, which must not read as this turn's result.
  func testACancelDuringTheTrailingCaptureWorksAfterASuccessfulTurn() {
    let (engine, recorder) = finalizing(afterSuccess: true)
    engine.sessionQueue.sync { engine.cancelTurn(source: "escape") }
    let idle = XCTNSPredicateExpectation(
      predicate: NSPredicate { _, _ in !self.isBusy(engine) }, object: nil)
    wait(for: [idle], timeout: 20)
    drain(engine)
    XCTAssertEqual(outcomes(recorder), ["success", "cancelled"])
  }

  func testStoppingDuringTheTrailingCaptureLeavesNoRowAndNoAudio() {
    let (engine, recorder) = finalizing()
    engine.sessionQueue.sync {}
    engine.stop()
    let released = XCTNSPredicateExpectation(
      predicate: NSPredicate { _, _ in
        engine.audioCapture.lock.lock()
        defer { engine.audioCapture.lock.unlock() }
        return engine.audioCapture.recordedPCMData.isEmpty
      }, object: nil)
    wait(for: [released], timeout: 20)
    drain(engine)
    XCTAssertEqual(outcomes(recorder), [])
  }
}
