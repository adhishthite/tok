// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import ApplicationServices
import XCTest

@testable import TokEngine

/// The work a turn does for its delivery while the transcript is still on its way.
final class DeliverySpeculationTests: XCTestCase {
  private let notes = FrontmostApp(
    processIdentifier: 4242, name: "Notes", bundleIdentifier: "com.apple.Notes")
  private let terminal = FrontmostApp(
    processIdentifier: 4242, name: "Terminal", bundleIdentifier: "com.apple.Terminal")
  private let provider = FakeAXProvider()
  private let clipboard = ClipboardDeliveryRecorder()
  private let recorder = EngineEventRecorder()
  private var answer: ((DictationEngine.RestResult) -> Void)?

  private func makeEngine(
    target: FrontmostApp, direct: Bool = true, restore: Bool = true, snapshotReady: Bool = false,
    cached: FrontmostApp? = nil
  ) -> DictationEngine {
    var config = EngineConfiguration()
    config.axInjectionEnabled = direct
    config.restoreClipboard = restore
    config.trailingSpace = true
    config.enableLiveWebSocket = false
    config.historyEnabled = false
    config.learnCorrections = false
    config.soundFeedback = false
    config.duckAudio = false
    config.postRollMs = 0
    config.keepMicrophoneWarm = true
    config.micIdleTimeoutSec = 0
    let engine = DictationEngine(config: config)
    engine.delegate = recorder
    engine.clipboard = clipboard.delivery
    engine.hasReadySnapshot = { snapshotReady }
    engine.isSecureInputActive = { false }
    engine.isAccessibilityTrusted = { true }
    engine.frontmostApps = FrontmostAppCache(
      center: NotificationCenter(), initial: cached ?? target, focusedProcess: { 4242 },
      workspaceProcess: { 4242 })
    engine.directInjector = AXTextInjector(provider: provider)
    engine.restTranscribe = { [weak self] _, completion in
      self?.answer = completion
      return CancellableRequest()
    }
    engine.turn = TurnContext(
      turnID: 0, target: target, configuration: config, settings: HotSettings(config),
      liveClient: nil, keyDownUptime: 0)
    return engine
  }

  /// Runs a spoken turn up to the point where only the service's answer is missing.
  private func speak(_ engine: DictationEngine) {
    engine.audioCapture.fixtureSpokenCapture(seconds: 1)
    engine.processingLock.withLock { engine.isProcessing = true }
    engine.sessionQueue.sync {
      engine.runTurnPipeline(keyUpTime: ProcessInfo.processInfo.systemUptime)
    }
    engine.drainRest()
    engine.probeQueue.sync {}
    engine.sessionQueue.sync {}
  }

  private func finish(_ engine: DictationEngine) throws -> TurnRecord {
    try XCTUnwrap(answer)(
      .success((text: "Words.", latencyMs: 1, inputTokens: nil, outputTokens: nil)))
    for _ in 0..<3 { engine.sessionQueue.sync {} }
    XCTAssertFalse(engine.processingLock.withLock { engine.isProcessing })
    let records = recorder.events.compactMap { event -> TurnRecord? in
      if case .turnSettled(let record) = event { return record }
      return nil
    }
    XCTAssertEqual(records.count, 1)
    return try XCTUnwrap(records.first)
  }

  func testTheFieldIsInspectedBeforeTheTextArrives() throws {
    let engine = makeEngine(target: notes)
    speak(engine)
    XCTAssertTrue(provider.calls.contains("isSelectedTextSettable"))
    XCTAssertTrue(provider.writtenTexts.isEmpty, "looking never writes")
    let inspections = provider.calls.filter { $0 == "role" }.count
    let record = try finish(engine)
    XCTAssertEqual(provider.writtenTexts, ["Words. "])
    XCTAssertEqual(provider.calls.filter { $0 == "role" }.count, inspections, "not asked again")
    XCTAssertEqual(record.deliveryOutcome, "dispatched")
    XCTAssertEqual(clipboard.calls, [], "AX insert never touches the clipboard")
  }

  func testADeclinedInsertPastesWithoutWaitingForTheClipboard() throws {
    provider.settableResult = .value(false)
    let engine = makeEngine(target: notes, snapshotReady: true)
    speak(engine)
    let record = try finish(engine)
    XCTAssertEqual(clipboard.calls, ["paste:Words. restore=true space=true allowed=true"])
    XCTAssertEqual(record.deliveryOutcome, "dispatched")
  }

  func testAReadySnapshotSkipsTheWaitOnThePasteRoute() throws {
    let engine = makeEngine(target: terminal, snapshotReady: true)
    speak(engine)
    let record = try finish(engine)
    XCTAssertEqual(clipboard.calls, ["paste:Words. restore=true space=true allowed=true"])
    XCTAssertTrue(provider.calls.isEmpty, "an excluded app is never asked")
    XCTAssertEqual(record.deliveryOutcome, "dispatched")
  }

  func testNothingIsReadWhenItCouldNotBeUsed() {
    speak(makeEngine(target: notes, direct: false))
    XCTAssertEqual(clipboard.calls, [], "the paste route prepared at key-down")
    speak(
      makeEngine(
        target: notes,
        cached: FrontmostApp(processIdentifier: 7, name: "Other", bundleIdentifier: "fixture")))
    XCTAssertEqual(clipboard.calls, [], "the destination is no longer in front")
    XCTAssertTrue(provider.calls.isEmpty)
    speak(makeEngine(target: notes, restore: false))
    XCTAssertEqual(clipboard.calls, [], "no restore, so no snapshot")
  }

  func testAFieldSwitchDuringTheRoundTripCopiesWithoutPasting() throws {
    let engine = makeEngine(target: notes, snapshotReady: true)
    speak(engine)
    provider.focusedResult = .value(AXUIElementCreateApplication(77))
    let record = try finish(engine)
    XCTAssertTrue(provider.writtenTexts.isEmpty, "never the field that lost focus")
    XCTAssertEqual(clipboard.calls, ["copy:Words."])
    XCTAssertEqual(record.deliveryOutcome, "copied")
  }
}
