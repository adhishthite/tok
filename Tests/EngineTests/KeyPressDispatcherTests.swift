// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AppKit
import XCTest

@testable import TokEngine

final class KeyPressDispatcherTests: XCTestCase {
  func testInjectReturnsAtKeyDownEvenWithKeyUpQueueSuspended() {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let returned = expectation(description: "returned while releases are blocked")
    let released = expectation(description: "balanced release")
    var events: [CGEventType] = []
    let keys = KeyPressDispatcher(pasteboard: board) { event in
      events.append(event.type)
      if event.type == .keyUp { released.fulfill() }
    }
    XCTAssertEqual(KeyPressDispatcher.defaultKeyHoldDuration, 0.010)
    XCTAssertEqual(keys.release.qos.qosClass, .userInteractive)
    keys.release.suspend()
    DispatchQueue.global().async {
      let result = TextInjector.$keys.withValue(keys) {
        TextInjector.inject(text: "test", restorePreviousClipboard: false, completionSound: false)
      }
      XCTAssertEqual(result.outcome, .dispatched)
      returned.fulfill()
    }
    wait(for: [returned], timeout: 2)
    XCTAssertEqual(events, [.keyDown])
    XCTAssertEqual(board.string(forType: .string), "test")
    keys.release.resume()
    wait(for: [released], timeout: 2)
    XCTAssertEqual(events, [.keyDown, .keyUp])
  }

  func testNextPasteCannotReplaceThePayloadUntilKeyUp() {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    var events: [String] = []
    let keys = KeyPressDispatcher(pasteboard: board) { event in
      let edge = event.type == .keyDown ? "down" : "up"
      events.append("\(edge) \(board.string(forType: .string) ?? "missing")")
    }
    for text in ["one", "two", "three"] {
      TextInjector.$keys.withValue(keys) {
        TextInjector.injectAsync(
          text: text, restorePreviousClipboard: false, completionSound: false
        ) {
          XCTAssertEqual($0.outcome, .dispatched)
        }
      }
    }
    keys.queue.sync {}
    XCTAssertEqual(events, ["down one", "up one", "down two", "up two", "down three", "up three"])
  }

  func testQueuedPressesResumeOnlyAfterEachMatchingKeyUp() throws {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let source = try XCTUnwrap(CGEventSource(stateID: .hidSystemState))
    let lock = NSLock()
    var edges: [String] = []
    let keys = KeyPressDispatcher(pasteboard: board) { event in
      let edge = event.type == .keyDown ? "down" : "up"
      let id = event.getIntegerValueField(.keyboardEventKeycode)
      lock.withLock { edges.append("\(edge) \(id)") }
    }
    let pairs = try (1...4).map { id in
      let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(id), keyDown: true)
      let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(id), keyDown: false)
      return try (XCTUnwrap(down), XCTUnwrap(up))
    }
    let drained = DispatchSemaphore(value: 0)
    keys.release.suspend()
    keys.queue.sync { keys.press(pairs[0].0, pairs[0].1) }
    for (down, up) in pairs.dropFirst() {
      keys.queue.async { keys.press(down, up) }
    }
    keys.queue.async { drained.signal() }
    XCTAssertEqual(drained.wait(timeout: .now() + 0.05), .timedOut)
    XCTAssertEqual(lock.withLock { edges }, ["down 1"])
    keys.release.resume()
    XCTAssertEqual(drained.wait(timeout: .now() + 2), .success)
    XCTAssertEqual(
      lock.withLock { edges }, (1...4).flatMap { ["down \($0)", "up \($0)"] })
  }

  func testDeniedPasteNeverMutatesOrPosts() {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let version = board.changeCount
    let keys = KeyPressDispatcher(pasteboard: board) { _ in XCTFail("unexpected key") }
    let result = TextInjector.$keys.withValue(keys) {
      TextInjector.inject(
        text: "cancelled", restorePreviousClipboard: false, completionSound: false,
        shouldDispatch: { .cancel })
    }
    XCTAssertEqual(result.outcome, .dispatchCancelled)
    XCTAssertEqual(board.changeCount, version)
  }
}
