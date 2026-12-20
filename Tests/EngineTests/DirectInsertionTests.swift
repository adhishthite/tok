// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import ApplicationServices
import XCTest

@testable import TokEngine

/// Which route a settled transcript takes to the destination, with both routes replaced.
final class DirectInsertionTests: XCTestCase {
  private let notes = FrontmostApp(
    processIdentifier: 4242, name: "Notes", bundleIdentifier: "com.apple.Notes")
  private let terminal = FrontmostApp(
    processIdentifier: 4242, name: "Terminal", bundleIdentifier: "com.apple.Terminal")
  private let paste = "paste:Fixture words. restore=true space=true allowed=true"

  private struct Harness {
    let engine: DictationEngine
    let provider: FakeAXProvider
    let clipboard: ClipboardDeliveryRecorder
    let recorder: EngineEventRecorder
  }

  private func makeHarness(
    enabled: Bool = true, restoreClipboard: Bool = true, target: FrontmostApp? = nil,
    shippedInjector: Bool = false, focused: @escaping () -> pid_t? = { 4242 }
  ) -> Harness {
    let target = target ?? notes
    var config = EngineConfiguration()
    config.axInjectionEnabled = enabled
    config.restoreClipboard = restoreClipboard
    config.trailingSpace = true
    config.enableLiveWebSocket = false
    config.historyEnabled = false
    config.learnCorrections = false
    config.soundFeedback = false
    config.duckAudio = false
    config.keepMicrophoneWarm = true
    config.micIdleTimeoutSec = 0
    let engine = DictationEngine(config: config)
    let recorder = EngineEventRecorder()
    engine.delegate = recorder
    let clipboard = ClipboardDeliveryRecorder()
    engine.clipboard = clipboard.delivery
    engine.hasReadySnapshot = { false }
    engine.isSecureInputActive = { false }
    engine.isAccessibilityTrusted = { true }
    engine.frontmostApps = FrontmostAppCache(
      center: NotificationCenter(), initial: target, focusedProcess: focused,
      workspaceProcess: { 4242 })
    let provider = FakeAXProvider()
    if !shippedInjector { engine.directInjector = AXTextInjector(provider: provider) }
    engine.turn = TurnContext(
      turnID: 0, target: target, configuration: config, settings: HotSettings(config),
      liveClient: nil, keyDownUptime: 0)
    return Harness(engine: engine, provider: provider, clipboard: clipboard, recorder: recorder)
  }

  /// Settles the fresh engine's turn #0, waits out a clipboard wait, and returns its one row.
  private func deliver(
    _ harness: Harness, text: String = "Fixture words.", file: StaticString = #filePath,
    line: UInt = #line
  ) throws -> TurnRecord {
    let engine = harness.engine
    engine.sessionQueue.sync {
      engine.isProcessing = true
      engine.settle(
        turnId: 0, route: "fixture",
        outcome: .success(
          text: text, transport: "fixture", firstTokenMs: 0, roundtripMs: 0,
          audioDuration: 1, keyUpTime: ProcessInfo.processInfo.systemUptime,
          captureFinalizeMs: 0, fallbackReason: nil, isLiveRoute: false,
          inputTokens: nil, outputTokens: nil))
    }
    for _ in 0..<3 { engine.sessionQueue.sync {} }
    XCTAssertFalse(engine.isProcessing, "the turn released the engine", file: file, line: line)
    let records = harness.recorder.events.compactMap { event -> TurnRecord? in
      if case .turnSettled(let record) = event { return record }
      return nil
    }
    XCTAssertEqual(records.count, 1, file: file, line: line)
    return try XCTUnwrap(records.first, file: file, line: line)
  }

  func testUnverifiedDestinationNeverReceivesText() throws {
    for direct in [true, false] {
      for (focused, workspace): (pid_t?, pid_t) in [(nil, 4242), (77, 4242), (4242, 77), (77, 77)] {
        let harness = makeHarness(enabled: direct)
        harness.engine.frontmostApps = FrontmostAppCache(
          center: NotificationCenter(), initial: notes,
          focusedProcess: { focused }, workspaceProcess: { workspace })
        let record = try deliver(harness)
        XCTAssertEqual(record.deliveryOutcome, "copied")
        XCTAssertTrue(harness.provider.writtenTexts.isEmpty)
        XCTAssertFalse(harness.clipboard.calls.contains { $0.hasPrefix("paste:") })
      }
    }
  }

  func testStaleCacheDefersSnapshotButCannotSkipIt() throws {
    let harness = makeHarness(enabled: false)
    harness.engine.frontmostApps.update(nil)
    harness.engine.prepareClipboard(for: notes)
    let record = try deliver(harness)
    XCTAssertEqual(harness.clipboard.calls, ["await", paste])
    XCTAssertEqual(record.deliveryOutcome, "dispatched")
  }

  func testPreparedPasteRechecksPermissionsAtBothGates() throws {
    for failOn in [2, 3] {
      for secure in [true, false] {
        let harness = makeHarness(enabled: false)
        var checks = 0
        if secure {
          harness.engine.isSecureInputActive = {
            checks += 1
            return checks >= failOn
          }
        } else {
          harness.engine.isAccessibilityTrusted = {
            checks += 1
            return checks < failOn
          }
        }
        let record = try deliver(harness)
        XCTAssertEqual(record.deliveryOutcome, "copied")
        XCTAssertEqual(
          harness.clipboard.calls.last, "paste:Fixture words. restore=true space=true allowed=false"
        )
      }
    }
  }

  func testUnrestorableClipboardIsPreserved() throws {
    for type in ["public.file-promise", "public.png"] {
      let harness = makeHarness(enabled: false)
      let result = ClipboardSnapshotPolicy.capture(itemTypes: [[type]]) { _, _ in
        XCTAssertEqual(type, "public.png")
        return Data(count: 5 * 1024 * 1024 + 1)
      }
      harness.clipboard.snapshotReady = result.isRestorable ? .ready : .unavailable
      let record = try deliver(harness)
      XCTAssertEqual(harness.clipboard.calls, ["await"])
      XCTAssertEqual(record.deliveryOutcome, "failed")
      XCTAssertTrue(record.error?.contains("restored") == true)
      XCTAssertEqual(record.text, "Fixture words.")
    }
    let harness = makeHarness(enabled: false)
    harness.clipboard.snapshotReady = .timedOut
    XCTAssertEqual(try deliver(harness).error, "Clipboard busy. Nothing pasted.")
    XCTAssertEqual(harness.clipboard.calls, ["await"])
  }

  func testUnrestorableClipboardIsPreservedOnDirectRouteCopyOnly() throws {
    for mode in ["focus", "secure", "revoked"] {
      let harness = makeHarness(
        enabled: true, restoreClipboard: true, focused: { mode == "focus" ? 77 : 4242 })
      if mode == "secure" { harness.engine.isSecureInputActive = { true } }
      if mode == "revoked" { harness.engine.isAccessibilityTrusted = { false } }
      harness.clipboard.snapshotReady = .unavailable
      let record = try deliver(harness)
      XCTAssertEqual(harness.clipboard.calls, ["await"], "mode=\(mode)")
      XCTAssertTrue(harness.provider.writtenTexts.isEmpty, "mode=\(mode)")
      XCTAssertEqual(record.deliveryOutcome, "failed", "mode=\(mode)")
      XCTAssertTrue(record.error?.contains("restored") == true, "mode=\(mode)")
    }
  }

  func testDeclinedInsertAndEscapeCannotOverwriteAnUnrestorableClipboard() throws {
    for cancel in [false, true] {
      let harness = makeHarness()
      harness.provider.settableResult = .value(false)
      harness.clipboard.snapshotReady = .unavailable
      if cancel {
        let engine = harness.engine
        harness.clipboard.onAwait = { [weak engine] in engine?.cancelTurn(source: "escape") }
      }
      let record = try deliver(harness)
      XCTAssertEqual(harness.clipboard.calls, ["await"])
      XCTAssertEqual(record.error, "Clipboard item can’t be restored. Nothing pasted.")
      XCTAssertTrue(harness.provider.writtenTexts.isEmpty)
    }
  }

  func testEmptyTranscriptSkipsClipboardWait() throws {
    let harness = makeHarness(enabled: false, restoreClipboard: true)
    let record = try deliver(harness, text: "   ")
    XCTAssertEqual(harness.clipboard.calls, [])
    XCTAssertEqual(record.outcome, "empty")
  }

  func testSystemWideElementMismatchFallsBackToClipboardPaste() throws {
    let harness = makeHarness(enabled: true, restoreClipboard: true, shippedInjector: true)
    harness.engine.frontmostApps = FrontmostAppCache(
      center: NotificationCenter(), initial: notes,
      focusedProcess: { 4242 }, focusedElementProcess: { 99 }, workspaceProcess: { 4242 })
    let record = try deliver(harness)
    XCTAssertEqual(harness.clipboard.calls, ["await", paste])
    XCTAssertEqual(record.deliveryOutcome, "dispatched")
  }

  func testOffPastesFromTheClipboardAndNeverAsksAccessibility() throws {
    let harness = makeHarness(enabled: false)
    harness.engine.prepareClipboard(for: notes)
    let record = try deliver(harness)
    XCTAssertEqual(harness.clipboard.calls, ["prepare", "await", paste])
    XCTAssertTrue(harness.provider.calls.isEmpty)
    XCTAssertEqual(record.deliveryOutcome, "dispatched")
  }

  func testInsertedTextLeavesTheClipboardAlone() throws {
    let harness = makeHarness()
    harness.engine.prepareClipboard(for: notes)
    let record = try deliver(harness)
    XCTAssertEqual(harness.provider.writtenTexts, ["Fixture words. "])
    XCTAssertEqual(harness.clipboard.calls, [])
    XCTAssertEqual(record.outcome, "success")
    XCTAssertEqual(record.deliveryOutcome, "dispatched")
    XCTAssertEqual(record.injected, true)
    XCTAssertEqual(record.text, "Fixture words.", "history keeps the text without the space")
    XCTAssertNil(record.error)
  }

  func testADeclinedInsertPastesOnceWithALateSnapshot() throws {
    let harness = makeHarness()
    harness.provider.settableResult = .value(false)
    harness.engine.prepareClipboard(for: notes)
    let record = try deliver(harness)
    XCTAssertEqual(harness.clipboard.calls, ["await", paste])
    XCTAssertTrue(harness.provider.writtenTexts.isEmpty)
    XCTAssertEqual(
      harness.provider.calls.filter { $0 == "focusedElement" }.count, 1, "one attempt per turn")
    XCTAssertEqual(record.outcome, "success")
    XCTAssertEqual(record.deliveryOutcome, "dispatched")
  }

  func testADeclinedInsertPastesAtOnceWhenNothingIsRestored() throws {
    let harness = makeHarness(restoreClipboard: false)
    harness.provider.setSelectedTextStatus = .attributeUnsupported
    let record = try deliver(harness)
    XCTAssertEqual(
      harness.clipboard.calls, ["paste:Fixture words. restore=false space=true allowed=true"])
    XCTAssertEqual(record.deliveryOutcome, "dispatched")
  }

  func testAnUnconfirmedInsertNeverPastes() throws {
    for status in [AXError.cannotComplete, .failure] {
      for restoreClipboard in [true, false] {
        let harness = makeHarness(restoreClipboard: restoreClipboard)
        harness.provider.setSelectedTextStatus = status
        let record = try deliver(harness)
        XCTAssertEqual(harness.provider.writtenTexts.count, 1)
        XCTAssertEqual(harness.clipboard.calls, [], "a paste could put the text in twice")
        XCTAssertEqual(record.outcome, "delivery_failed")
        XCTAssertEqual(record.deliveryOutcome, "unconfirmed")
        XCTAssertEqual(record.injected, false)
        XCTAssertEqual(record.text, "Fixture words.", "the words are kept")
        XCTAssertNotNil(record.error)
      }
    }
  }

  func testAnExcludedAppKeepsTheEagerSnapshotAndThePaste() throws {
    let harness = makeHarness(target: terminal)
    harness.engine.prepareClipboard(for: terminal)
    _ = try deliver(harness)
    XCTAssertEqual(harness.clipboard.calls, ["prepare", "await", paste])
    XCTAssertTrue(harness.provider.calls.isEmpty)
  }

  func testSpeculativeFocusCacheHitNeverReplacesDeliveryVerification() {
    var queries = 0
    let apps = FrontmostAppCache(
      center: NotificationCenter(), initial: notes,
      focusedProcess: {
        queries += 1
        return 77
      }, workspaceProcess: { 77 })
    XCTAssertEqual(apps.cachedOrVerifiedPID(expected: 4242), 4242)
    XCTAssertEqual(queries, 0)
    XCTAssertEqual(apps.cachedOrVerifiedPID(expected: 77), 77)
    XCTAssertNil(apps.verifiedProcessIdentifier(timeout: 0))
    XCTAssertEqual(apps.verifiedProcessIdentifier(), 77)
    XCTAssertEqual(queries, 2)
  }

  func testALiveFocusChangeCopiesInsteadOfInserting() throws {
    // The cache still says Notes. Only the live answer knows better.
    let harness = makeHarness(focused: { 77 })
    let record = try deliver(harness)
    XCTAssertTrue(harness.provider.calls.isEmpty)
    XCTAssertEqual(harness.clipboard.calls, ["await", "copy:Fixture words."])
    XCTAssertEqual(record.deliveryOutcome, "copied")
  }

  func testAFocusChangeDuringTheAttemptCopiesWhateverTheRestoreSetting() throws {
    for restoreClipboard in [true, false] {
      var focused: pid_t = 4242
      let harness = makeHarness(restoreClipboard: restoreClipboard, focused: { focused })
      let provider = harness.provider
      // The engine's own check passes. The app changes before the injector's last one.
      provider.onFrontmostPID = { call in
        guard call == 2 else { return }
        focused = 77
        provider.pid = 77
      }
      let record = try deliver(harness)
      XCTAssertTrue(provider.writtenTexts.isEmpty)
      XCTAssertEqual(
        harness.clipboard.calls,
        restoreClipboard ? ["await", "copy:Fixture words."] : ["copy:Fixture words."])
      XCTAssertEqual(record.outcome, "success")
      XCTAssertEqual(record.deliveryOutcome, "copied")
      XCTAssertNil(record.error)
    }
  }

  func testAnElementInAnotherProcessCopiesWithoutPasting() throws {
    for restoreClipboard in [true, false] {
      let harness = makeHarness(restoreClipboard: restoreClipboard)
      harness.provider.elementPIDResult = .value(99)
      let record = try deliver(harness)
      XCTAssertEqual(
        harness.clipboard.calls,
        restoreClipboard ? ["await", "copy:Fixture words."] : ["copy:Fixture words."])
      XCTAssertEqual(record.deliveryOutcome, "copied")
    }
  }

  func testMissingFocusOrMissingTargetCannotAuthorizeDelivery() throws {
    for direct in [true, false] {
      for missingTarget in [true, false] {
        let harness = makeHarness(enabled: direct, focused: { nil })
        if missingTarget {
          let turn = harness.engine.turn
          harness.engine.turn = TurnContext(
            turnID: 0, target: nil, configuration: turn.configuration, settings: turn.settings,
            liveClient: nil, keyDownUptime: 0)
          harness.engine.frontmostApps.update(nil)
        }
        let record = try deliver(harness)
        XCTAssertEqual(harness.clipboard.calls, ["await", "copy:Fixture words."])
        XCTAssertTrue(harness.provider.calls.isEmpty)
        XCTAssertEqual(record.deliveryOutcome, "copied")
      }
    }
  }

  func testFocusLostAtDispatchStillCopiesTheTranscript() throws {
    var focused: pid_t? = 4242
    let harness = makeHarness(enabled: false, restoreClipboard: false) {
      defer { focused = nil }
      return focused
    }
    let record = try deliver(harness)
    XCTAssertEqual(
      harness.clipboard.calls, ["paste:Fixture words. restore=false space=true allowed=false"])
    XCTAssertEqual(record.deliveryOutcome, "copied")
  }

  func testSecureSubroleNeverFallsThroughToCommandV() throws {
    let harness = makeHarness()
    let record = try FakeAXProvider.$subroleResult.withValue(
      .value(kAXSecureTextFieldSubrole as String)
    ) { try deliver(harness) }
    XCTAssertEqual(harness.clipboard.calls, ["await", "copy:Fixture words."])
    XCTAssertTrue(harness.provider.writtenTexts.isEmpty)
    XCTAssertEqual(record.deliveryOutcome, "copied")
  }

  func testEscapeDuringTheFallbackWaitCopiesInsteadOfPasting() throws {
    let harness = makeHarness()
    harness.provider.roleResult = .value(kAXButtonRole as String)
    let engine = harness.engine
    // The engine calls this on sessionQueue, so the cancel lands before the wait ends.
    harness.clipboard.onAwait = { engine.cancelTurn(source: "escape") }
    let record = try deliver(harness)
    XCTAssertEqual(harness.clipboard.calls, ["await", "copy:Fixture words."])
    XCTAssertEqual(record.deliveryOutcome, "copied")
  }

  func testTheShippedInjectorStopsWhenSecureInputStarts() throws {
    let harness = makeHarness(shippedInjector: true)
    // The first check passes; a password field takes over before the insertion begins.
    var checks = 0
    harness.engine.isSecureInputActive = {
      checks += 1
      return checks > 1
    }
    let record = try deliver(harness)
    XCTAssertEqual(harness.clipboard.calls, ["await", "copy:Fixture words."])
    XCTAssertEqual(record.deliveryOutcome, "copied")
  }
}
