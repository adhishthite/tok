// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation
import XCTest

@testable import TokEngine

/// MIC_WARM_HOLD_SECONDS keeps an on-demand microphone open after speech and after nothing
/// else. The hardware is replaced, so no test opens a microphone.
final class MicrophoneWarmHoldTests: XCTestCase {
  private var releases = 0  // Lifecycle queue only.
  private var restCompletion: ((DictationEngine.RestResult) -> Void)?

  private func configuration(hold: Int) -> EngineConfiguration {
    var config = EngineConfiguration()
    config.enableLiveWebSocket = false
    config.historyEnabled = false
    config.learnCorrections = false
    config.soundFeedback = false
    config.duckAudio = false
    config.postRollMs = 0
    config.keepMicrophoneWarm = false
    config.micWarmHoldSeconds = hold
    return config
  }

  private func makeEngine(hold: Int = 25) -> DictationEngine {
    let engine = DictationEngine(config: configuration(hold: hold), delivery: .sink { _ in })
    engine.audioCapture.lifecycle = MicrophoneLifecycle(
      rebuild: { true }, stop: { [weak self] in self?.releases += 1 }, running: { true },
      interrupted: { _ in })
    engine.restTranscribe = { [weak self] _, completion in
      self?.restCompletion = completion
      return CancellableRequest()
    }
    return engine
  }

  private func finishCapture(_ engine: DictationEngine) {
    engine.processingLock.lock()
    engine.isProcessing = true
    engine.processingLock.unlock()
    engine.sessionQueue.sync {
      engine.runTurnPipeline(keyUpTime: ProcessInfo.processInfo.systemUptime)
    }
    drain(engine)
  }

  private func speak(_ engine: DictationEngine) {
    engine.audioCapture.fixtureSpokenCapture(seconds: 1)
    finishCapture(engine)
  }

  /// Runs everything the engine has queued on the REST and session queues and then on main.
  private func drain(_ engine: DictationEngine) {
    for _ in 0..<3 {
      engine.drainRest()
      let ran = expectation(description: "main queue ran")
      DispatchQueue.main.async { ran.fulfill() }
      wait(for: [ran], timeout: 10)
    }
  }

  private func releaseCount(_ engine: DictationEngine) -> Int {
    engine.audioCapture.lifecycle.queue.sync { releases }
  }

  func testSpeechKeepsTheMicrophoneOpenUntilTheHoldEnds() throws {
    let engine = makeEngine()
    speak(engine)
    XCTAssertEqual(releaseCount(engine), 0)
    XCTAssertNotNil(engine.micIdleWorkItem)

    let answer = try XCTUnwrap(restCompletion)
    answer(.success((text: "Words.", latencyMs: 1, inputTokens: 10, outputTokens: 2)))
    drain(engine)
    XCTAssertTrue(engine.turnSettled)
    XCTAssertEqual(releaseCount(engine), 0, "the turn settling does not end the hold")

    let hold = try XCTUnwrap(engine.micIdleWorkItem)
    hold.perform()
    hold.cancel()
    XCTAssertEqual(releaseCount(engine), 1)
    XCTAssertNil(engine.micIdleWorkItem)
    engine.stop()
  }

  func testSpeechWithoutAHoldReleasesAtOnce() {
    let engine = makeEngine(hold: 0)
    speak(engine)
    XCTAssertEqual(releaseCount(engine), 1)
    XCTAssertNil(engine.micIdleWorkItem)
    engine.stop()
  }

  func testRejectedAndInterruptedCapturesReleaseAtOnce() {
    let captures: [(String, (AudioCaptureEngine) -> Void)] = [
      ("micro-click", { $0.fixtureRejectedCapture(silent: false) }),
      ("silent clip", { $0.fixtureRejectedCapture(silent: true) }),
      ("interrupted", { $0.fixtureInterruptedCapture() }),
    ]
    for (name, prepare) in captures {
      let engine = makeEngine()
      let before = releases
      prepare(engine.audioCapture)
      finishCapture(engine)
      XCTAssertGreaterThan(releaseCount(engine), before, name)
      XCTAssertNil(engine.micIdleWorkItem, name)
      engine.stop()
      releaseBarrier(engine)
    }
  }

  func testADiscardedCaptureReleasesAtOnce() {
    // announce is true for a cancel and false for a chord.
    for announce in [true, false] {
      let engine = makeEngine()
      let before = releases
      engine.audioCapture.fixtureSpokenCapture(seconds: 1)
      engine.discardCapture(record: announce, announce: announce)
      drain(engine)
      XCTAssertGreaterThan(releaseCount(engine), before)
      XCTAssertNil(engine.micIdleWorkItem)
      engine.stop()
      releaseBarrier(engine)
    }
  }

  func testCancellingAFinishingTurnEndsItsHold() {
    let engine = makeEngine()
    speak(engine)
    XCTAssertNotNil(engine.micIdleWorkItem)
    engine.sessionQueue.sync { engine.cancelTurn(source: "escape") }
    drain(engine)
    XCTAssertGreaterThan(releaseCount(engine), 0)
    XCTAssertNil(engine.micIdleWorkItem)
    engine.stop()
  }

  func testTurningTheHoldOffReleasesAnArmedHold() throws {
    let engine = makeEngine()
    speak(engine)
    let hold = try XCTUnwrap(engine.micIdleWorkItem)
    engine.applyHotSettings(from: configuration(hold: 60))
    XCTAssertEqual(releaseCount(engine), 0, "a hold that is still on keeps running")
    engine.applyHotSettings(from: configuration(hold: 0))
    XCTAssertTrue(hold.isCancelled)
    XCTAssertNil(engine.micIdleWorkItem)
    XCTAssertEqual(releaseCount(engine), 1)
    engine.stop()
  }

  func testTurningTheHoldOffLeavesTheIdleTimeoutAlone() {
    var config = configuration(hold: 0)
    config.keepMicrophoneWarm = true
    let engine = DictationEngine(config: config, delivery: .sink { _ in })
    let idle = DispatchWorkItem {}
    engine.micIdleWorkItem = idle
    engine.applyHotSettings(from: config)
    XCTAssertFalse(idle.isCancelled)
    engine.stop()
  }

  /// stop() releases the hardware too; waits for that so the next engine starts a clean count.
  private func releaseBarrier(_ engine: DictationEngine) {
    engine.audioCapture.lifecycle.queue.sync {}
  }
}
