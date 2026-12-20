// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AVFoundation
import AppKit
import AudioToolbox
import Carbon
import CoreAudio
import Foundation
import IOKit
import Network
import SQLite3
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

  func testDeliveryRevokedAfterClipboardWriteCancelsKeyPostAndKeepsDictation() {
    let keyQueue = DispatchQueue(label: "tok.test.late-paste-cancellation")
    let completed = expectation(description: "paste cancelled")
    let restored = expectation(description: "clipboard restored")
    restored.isInverted = true
    let clipboard = ClipboardFixture()
    let dispatcher = KeyPressDispatcher(
      queue: keyQueue,
      postKeyDown: {
        XCTFail("Delivery was revoked before key-down")
        return false
      },
      postKeyUp: { XCTFail("No key-down was posted") })

    keyQueue.sync {
      var allowed = true
      let shouldDispatch = { allowed }
      XCTAssertTrue(shouldDispatch())
      let original = clipboard.read()
      clipboard.lock.lock()
      clipboard.payload = "dictation"
      clipboard.revision += 1
      let writtenVersion = clipboard.revision
      clipboard.lock.unlock()

      TextInjector.dispatchWrittenPaste(
        payloadLength: 9, completionSound: false,
        shouldDispatch: shouldDispatch,
        clipboardMatches: { clipboard.version() == writtenVersion },
        restore: {
          clipboard.lock.lock()
          XCTAssertEqual(clipboard.payload, "dictation")
          clipboard.payload = original
          clipboard.lock.unlock()
          restored.fulfill()
        },
        dispatch: { shouldPost, finished in
          dispatcher.dispatchPaste(shouldPost: shouldPost, completion: finished)
        },
        completion: { outcome in
          XCTAssertEqual(outcome, .copied)
          completed.fulfill()
        })
      allowed = false
    }

    wait(for: [completed], timeout: 2)
    wait(for: [restored], timeout: 0.1)
    XCTAssertEqual(clipboard.read(), "dictation")
  }

  func testReferenceFixtures() throws {
    // These tests use an in-memory provider. They never read or write the system clipboard.

    func clipboardReady(_ prep: ClipboardPreparation<String>, timeout: Double = 1) -> Bool {
      let done = DispatchSemaphore(value: 0)
      var ready = false
      prep.awaitPrepared(timeout: timeout) { value in
        ready = value == .ready
        done.signal()
      }
      _ = done.wait(timeout: .now() + timeout + 1)
      return ready
    }
    let clipboardFixture = ClipboardFixture()
    let clipboardPrep = ClipboardPreparation(
      version: { clipboardFixture.version() }, read: { clipboardFixture.read() })
    clipboardPrep.prepare()
    check(clipboardReady(clipboardPrep), "clipboard snapshot prepares asynchronously")
    check(clipboardPrep.take()?.contents == "original", "snapshot preserves exact contents")
    check(clipboardPrep.take() == nil, "snapshot consumed once")
    clipboardFixture.lock.lock()
    clipboardFixture.payload = ""
    clipboardFixture.lock.unlock()
    clipboardPrep.prepare()
    check(clipboardReady(clipboardPrep), "empty clipboard is a valid snapshot")
    check(clipboardPrep.take()?.contents == "", "empty clipboard can be restored")
    clipboardPrep.prepare()
    check(clipboardReady(clipboardPrep), "prepare snapshot before external copy")
    clipboardFixture.lock.lock()
    clipboardFixture.revision += 1
    clipboardFixture.lock.unlock()
    check(clipboardPrep.take() == nil, "new user copy invalidates prepared snapshot")
    check(clipboardReady(clipboardPrep), "await refreshes a missing snapshot")
    clipboardFixture.lock.lock()
    clipboardFixture.revision += 1
    clipboardFixture.lock.unlock()
    check(clipboardReady(clipboardPrep), "await refreshes a stale snapshot")
    check(
      clipboardPrep.take()?.version == clipboardFixture.version(),
      "refresh uses current clipboard version")
    clipboardFixture.lock.lock()
    clipboardFixture.payload = nil
    clipboardFixture.lock.unlock()
    clipboardPrep.prepare()
    check(
      !clipboardReady(clipboardPrep, timeout: 0.03), "failed representation read is unavailable")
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
      !clipboardReady(clipboardPrep, timeout: 0.03), "provider stall has bounded asynchronous wait")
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
    check(clipboardReady(clipboardPrep), "latest coalesced request becomes ready")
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
    var discardedReady = true
    clipboardPrep.awaitPrepared(timeout: 1) { value in
      discardedReady = value == .ready
      discardedDone.signal()
    }
    clipboardPrep.discard()
    check(
      discardedDone.wait(timeout: .now() + 1) == .success && !discardedReady,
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

    // audit F27: the restore waits longer for bigger payloads, and never past 3 s.
    check(
      TextInjector.restoreDelay(forPayloadLength: 0) == 1.0, "an empty payload keeps the 1 s base")
    check(
      TextInjector.restoreDelay(forPayloadLength: 10_000) > 1.0,
      "a large payload waits longer than the base")
    check(
      TextInjector.restoreDelay(forPayloadLength: 2_000) == 3.0,
      "the restore delay reaches the 3 s cap at 2,000 characters")
    check(
      TextInjector.restoreDelay(forPayloadLength: 100_000_000) == 3.0,
      "the restore delay is capped at 3 s")
    check(
      TextInjector.restoreDelay(forPayloadLength: 500)
        < TextInjector.restoreDelay(forPayloadLength: 5000),
      "the restore delay grows with the payload")

  }
}
