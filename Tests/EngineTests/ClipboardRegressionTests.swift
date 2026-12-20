// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AppKit
import XCTest

@testable import TokEngine

final class ClipboardRegressionTests: XCTestCase {
  func testSyntheticPasteEventsCarryMarkerWithoutSuppressingLocalEvents() throws {
    let source = try XCTUnwrap(CGEventSource(stateID: .hidSystemState))
    source.localEventsSuppressionInterval = 0.25
    let (down, up) = try XCTUnwrap(TextInjector.pasteEvents(source: source))
    XCTAssertEqual(source.localEventsSuppressionInterval, 0)
    XCTAssertEqual(down.type, .keyDown)
    XCTAssertEqual(up.type, .keyUp)
    for event in [down, up] {
      XCTAssertEqual(event.flags, .maskCommand)
      XCTAssertEqual(
        event.getIntegerValueField(.eventSourceUserData), TextInjector.syntheticEventMarker)
    }
  }

  func testCurrentSnapshotSurvivesTurnCleanupAndPreparation() {
    let fixture = ClipboardFixture()
    let prep = ClipboardPreparation(version: fixture.version, read: fixture.read)
    prep.prepare()
    prep.queue.sync {}
    XCTAssertTrue(prep.hasReadySnapshot())
    prep.invalidateIfStale()
    prep.prepare()
    prep.queue.sync {}
    XCTAssertEqual(fixture.reads, 1)
    XCTAssertTrue(prep.hasReadySnapshot())
    fixture.revision += 1
    XCTAssertFalse(prep.hasReadySnapshot())
    prep.invalidateIfStale()
    XCTAssertNil(prep.take())
  }

  func testIdleSnapshotReleasesContentsWithoutAClipboardChange() {
    final class Payload {
      let released: XCTestExpectation
      init(_ released: XCTestExpectation) { self.released = released }
      deinit { released.fulfill() }
    }
    let released = expectation(description: "idle clipboard contents released")
    let prep = ClipboardPreparation(
      version: { 1 }, read: { Payload(released) }, lifetime: 0.05)
    prep.prepare()
    prep.queue.sync {}
    XCTAssertTrue(prep.hasReadySnapshot())
    wait(for: [released], timeout: 2)
    XCTAssertFalse(prep.hasReadySnapshot())
    XCTAssertNil(prep.take())
  }

  func testAnInFlightReadCannotReplaceTheOriginalWithTemporaryText() {
    let fixture = ClipboardFixture()
    fixture.payload = "temporary transcript"
    fixture.blocked = true
    let prep = ClipboardPreparation(version: fixture.version, read: fixture.read)
    prep.prepare()
    XCTAssertEqual(fixture.entered.wait(timeout: .now() + 1), .success)
    let ready = expectation(description: "reuse satisfies pending waiter")
    prep.awaitPrepared(timeout: 1) { available in
      XCTAssertEqual(available, .ready)
      ready.fulfill()
    }
    prep.reuse("original", version: fixture.version())
    fixture.release.signal()
    prep.queue.sync {}
    wait(for: [ready], timeout: 2)
    XCTAssertEqual(prep.take()?.contents, "original")
  }

  func testUserCopyDuringTheFocusCheckPreventsThePaste() {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    board.clearContents()
    XCTAssertTrue(board.setString("original", forType: .string))
    let keys = KeyPressDispatcher(pasteboard: board) { _ in XCTFail("unexpected key") }
    TextInjector.$keys.withValue(keys) {
      TextInjector.prepareClipboard()
      keys.preparation.queue.sync {}
      XCTAssertTrue(TextInjector.hasReadySnapshot())
      let result = TextInjector.inject(text: "dictation", completionSound: false) {
        board.clearContents()
        XCTAssertTrue(board.setString("new copy", forType: .string))
        return .paste
      }
      XCTAssertEqual(result.outcome, .clipboardUnavailable)
      XCTAssertEqual(board.string(forType: .string), "new copy")
    }
  }

  func testCopyOnlyChecksVersionAndLeavesDictationForManualPaste() {
    for userCopies in [false, true] {
      let board = NSPasteboard.withUniqueName()
      defer { board.releaseGlobally() }
      board.clearContents()
      XCTAssertTrue(board.setString("original", forType: .string))
      let keys = KeyPressDispatcher(pasteboard: board) { _ in XCTFail("unexpected key") }
      TextInjector.$keys.withValue(keys) {
        TextInjector.prepareClipboard()
        keys.preparation.queue.sync {}
        let result = TextInjector.inject(text: "dictation", completionSound: false) {
          if userCopies {
            board.clearContents()
            XCTAssertTrue(board.setString("new copy", forType: .string))
          }
          return .copy
        }
        XCTAssertEqual(result.outcome, userCopies ? .clipboardUnavailable : .copied)
        XCTAssertFalse(TextInjector.hasReadySnapshot())
        let drained = expectation(description: "past the restoration deadline")
        let delay = TextInjector.restoreDelay(forPayloadLength: "dictation".count)
        keys.queue.asyncAfter(deadline: .now() + delay + 0.1) { drained.fulfill() }
        wait(for: [drained], timeout: 2)
        XCTAssertEqual(board.string(forType: .string), userCopies ? "new copy" : "dictation")
      }
    }
  }

  func testBackToBackPastesRestoreOriginalAndRespectAnExternalCopy() {
    for externalCopy in [false, true] {
      let board = NSPasteboard.withUniqueName()
      defer { board.releaseGlobally() }
      board.clearContents()
      XCTAssertTrue(board.setString("original", forType: .string))
      let keys = KeyPressDispatcher(pasteboard: board) { _ in }
      TextInjector.$keys.withValue(keys) {
        TextInjector.prepareClipboard()
        keys.preparation.queue.sync {}
        var checks = 0
        for text in ["one", "two"] {
          TextInjector.discardPreparedClipboard()
          XCTAssertTrue(TextInjector.hasReadySnapshot())
          let result = TextInjector.inject(
            text: text, completionSound: false,
            shouldDispatch: {
              checks += 1
              return .paste
            })
          XCTAssertEqual(result.outcome, .dispatched)
          XCTAssertEqual(board.string(forType: .string), text)
        }
        XCTAssertEqual(checks, 2)
        if externalCopy {
          board.clearContents()
          XCTAssertTrue(board.setString("other", forType: .string))
        }
        let done = expectation(description: "restore timers drained")
        let delay = TextInjector.restoreDelay(forPayloadLength: "two".count)
        keys.queue.asyncAfter(deadline: .now() + delay + 0.1) { done.fulfill() }
        wait(for: [done], timeout: 2)
        XCTAssertEqual(board.string(forType: .string), externalCopy ? "other" : "original")
        XCTAssertEqual(TextInjector.hasReadySnapshot(), !externalCopy)
      }
    }
  }

  func testReferenceFixtures() throws {
    // These tests use an in-memory provider. They never read or write the system clipboard.

    func clipboardReadiness(_ prep: ClipboardPreparation<String>, timeout: Double = 1)
      -> ClipboardReadiness?
    {
      let done = DispatchSemaphore(value: 0)
      var ready: ClipboardReadiness?
      prep.awaitPrepared(timeout: timeout) { value in
        ready = value
        done.signal()
      }
      _ = done.wait(timeout: .now() + timeout + 1)
      return ready
    }
    let clipboardFixture = ClipboardFixture()
    let clipboardPrep = ClipboardPreparation(
      version: { clipboardFixture.version() }, read: { clipboardFixture.read() })
    clipboardPrep.prepare()
    check(clipboardReadiness(clipboardPrep) == .ready, "clipboard snapshot prepares asynchronously")
    check(clipboardPrep.take()?.contents == "original", "snapshot preserves exact contents")
    check(clipboardPrep.take() == nil, "snapshot consumed once")
    clipboardFixture.lock.lock()
    clipboardFixture.payload = ""
    clipboardFixture.lock.unlock()
    clipboardPrep.prepare()
    check(clipboardReadiness(clipboardPrep) == .ready, "empty clipboard is a valid snapshot")
    check(clipboardPrep.take()?.contents == "", "empty clipboard can be restored")
    clipboardPrep.prepare()
    check(clipboardReadiness(clipboardPrep) == .ready, "prepare snapshot before external copy")
    clipboardFixture.lock.lock()
    clipboardFixture.revision += 1
    clipboardFixture.lock.unlock()
    check(clipboardPrep.take() == nil, "new user copy invalidates prepared snapshot")
    check(clipboardReadiness(clipboardPrep) == .ready, "await refreshes a missing snapshot")
    clipboardFixture.lock.lock()
    clipboardFixture.revision += 1
    clipboardFixture.lock.unlock()
    check(clipboardReadiness(clipboardPrep) == .ready, "await refreshes a stale snapshot")
    check(
      clipboardPrep.take()?.version == clipboardFixture.version(),
      "refresh uses current clipboard version")
    clipboardFixture.lock.lock()
    clipboardFixture.payload = nil
    clipboardFixture.lock.unlock()
    clipboardPrep.prepare()
    check(
      clipboardReadiness(clipboardPrep, timeout: 0.03) == .unavailable,
      "failed representation read is unavailable")
    check(clipboardPrep.take() == nil, "failed provider cannot become empty snapshot")
    clipboardFixture.lock.lock()
    clipboardFixture.payload = "original"
    clipboardFixture.blocked = true
    clipboardFixture.lock.unlock()
    clipboardPrep.prepare()
    check(
      clipboardFixture.entered.wait(timeout: .now() + 1) == .success, "blocked provider started")
    let clipboardWaitStart = ProcessInfo.processInfo.systemUptime
    check(
      clipboardReadiness(clipboardPrep, timeout: 0.03) == .timedOut,
      "provider stall has bounded asynchronous wait")
    check(
      ProcessInfo.processInfo.systemUptime - clipboardWaitStart < 0.5,
      "timeout does not wait for blocked provider")
    clipboardFixture.lock.lock()
    let initialReads = clipboardFixture.reads
    clipboardFixture.lock.unlock()
    for _ in 0..<10000 { clipboardPrep.prepare() }
    clipboardFixture.lock.lock()
    clipboardFixture.blocked = false
    clipboardFixture.lock.unlock()
    clipboardFixture.release.signal()
    check(clipboardReadiness(clipboardPrep) == .ready, "latest coalesced request becomes ready")
    clipboardFixture.lock.lock()
    let extraReads = clipboardFixture.reads - initialReads
    clipboardFixture.lock.unlock()
    check(extraReads == 1, "rapid preparations coalesce to one pending provider read")
    check(clipboardPrep.take()?.contents == "original", "latest snapshot remains usable")
    clipboardFixture.lock.lock()
    clipboardFixture.blocked = true
    clipboardFixture.lock.unlock()
    clipboardPrep.prepare()
    check(
      clipboardFixture.entered.wait(timeout: .now() + 1) == .success,
      "discard test provider started")
    let discardedDone = DispatchSemaphore(value: 0)
    var discardedReady: ClipboardReadiness?
    clipboardPrep.awaitPrepared(timeout: 1) { value in
      discardedReady = value
      discardedDone.signal()
    }
    clipboardPrep.discard()
    check(
      discardedDone.wait(timeout: .now() + 1) == .success && discardedReady == .unavailable,
      "discard resolves waiters without provider completion")
    clipboardFixture.release.signal()
    check(clipboardPrep.take() == nil, "discard cannot expose obsolete contents")
    let changingFixture = ClipboardFixture()
    changingFixture.blocked = true
    let changingPrep = ClipboardPreparation(
      version: { changingFixture.version() }, read: { changingFixture.read() })
    changingPrep.prepare()
    check(
      changingFixture.entered.wait(timeout: .now() + 1) == .success, "changing provider started")
    let changingDone = DispatchSemaphore(value: 0)
    var changingReady = false
    changingPrep.awaitPrepared(timeout: 1) { value in
      changingReady = value == .ready
      changingDone.signal()
    }
    changingFixture.lock.lock()
    changingFixture.revision = 2
    changingFixture.payload = "new copy"
    changingFixture.blocked = false
    changingFixture.lock.unlock()
    changingFixture.release.signal()
    check(
      changingDone.wait(timeout: .now() + 2) == .success && changingReady,
      "copy during materialization refreshes within wait")
    check(
      changingPrep.take()?.contents == "new copy",
      "concurrent copy uses new contents rather than partial snapshot")

  }

  func testRestoreDelayScalesToThreeSeconds() {
    for (length, expected) in [(-1, 1.0), (0, 1.0), (500, 1.5), (2000, 3), (100_000_000, 3)] {
      XCTAssertEqual(TextInjector.restoreDelay(forPayloadLength: length), expected, accuracy: 1e-9)
    }
  }
}
