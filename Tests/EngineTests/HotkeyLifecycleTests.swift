// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import XCTest

@testable import TokEngine

/// The shortcut listener on its own thread, with both taps replaced.
final class HotkeyLifecycleTests: XCTestCase {
  private let tapsLock = NSLock()
  private var createdTaps: [FakeHotkeyTap] = []
  private var taps: [FakeHotkeyTap] {
    tapsLock.lock()
    defer { tapsLock.unlock() }
    return createdTaps
  }

  /// `refusedTap` is the index of the tap macOS refuses to create.
  private func makeManager(
    _ binding: HotkeyManager.KeyBinding = .fn, mode: String = "push_to_talk",
    refusedTap: Int? = nil
  ) -> HotkeyManager {
    let manager = HotkeyManager(binding: binding, mode: mode)
    manager.makeTap = { [weak self] mask, handler in
      guard let self else { return nil }
      tapsLock.lock()
      defer { tapsLock.unlock() }
      guard createdTaps.count != refusedTap else { return nil }
      let tap = FakeHotkeyTap(mask: mask, handler: handler)
      createdTaps.append(tap)
      return tap
    }
    return manager
  }

  private func event(_ keyCode: CGKeyCode, flags: CGEventFlags = []) throws -> CGEvent {
    let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true))
    event.flags = flags
    return event
  }

  private func fn(pressed: Bool) throws -> CGEvent {
    try event(63, flags: pressed ? .maskSecondaryFn : [])
  }

  private func drainMain() {
    let ran = expectation(description: "main queue ran")
    DispatchQueue.main.async { ran.fulfill() }
    wait(for: [ran], timeout: 10)
  }

  func testEscapeIsHeardFromThePressUntilTheTurnEnds() throws {
    let manager = makeManager()
    var cancels = 0
    var releases = 0
    manager.onCancelKey = { cancels += 1 }
    manager.onKeyUp = { _ in releases += 1 }
    XCTAssertTrue(manager.start())
    let (primary, secondary) = (taps[0], taps[1])
    let escape = try event(HotkeyManager.escapeKeyCode)
    XCTAssertTrue(primary.isEnabled)
    XCTAssertFalse(secondary.isEnabled, "ordinary typing must not wake Tok while it is idle")

    // The hold itself is enough: main has not answered the press yet.
    primary.send(.flagsChanged, try fn(pressed: true))
    XCTAssertTrue(secondary.isEnabled)
    // Main answers, the hold locks or is released, and the turn is still being processed.
    manager.setTurnActive(true)
    primary.send(.flagsChanged, try fn(pressed: false))
    XCTAssertTrue(secondary.isEnabled)
    secondary.send(.keyDown, escape)
    drainMain()
    XCTAssertEqual(releases, 1)
    XCTAssertEqual(cancels, 1)

    manager.setTurnActive(false)
    secondary.onHotkeyThread()
    XCTAssertFalse(secondary.isEnabled)
    secondary.send(.keyDown, escape)
    drainMain()
    XCTAssertEqual(cancels, 1)
    manager.stop()
  }

  func testAShortHoldWithoutATurnTurnsTheSecondTapOffAgain() throws {
    let manager = makeManager()
    XCTAssertTrue(manager.start())
    taps[0].send(.flagsChanged, try fn(pressed: true))
    XCTAssertTrue(taps[1].isEnabled)
    taps[0].send(.flagsChanged, try fn(pressed: false))
    XCTAssertFalse(taps[1].isEnabled)
    manager.stop()
  }

  func testShortcutLookupMatchesAllFunctionKeyBindings() {
    let codes: [CGKeyCode] = [0x69, 0x6B, 0x71, 0x6A, 0x40, 0x4F, 0x50, 0x5A]
    for (index, code) in codes.enumerated() {
      let key = "F\(index + 13)"
      XCTAssertEqual(ShortcutSupport.keyCode(for: key), code)
      guard case .fKey(let binding) = HotkeyManager.KeyBinding.from(string: key) else {
        return XCTFail("Expected function key")
      }
      XCTAssertEqual(binding, code)
    }
    XCTAssertEqual(ShortcutSupport.keyCode(for: "right_alt"), 61)
    XCTAssertEqual(ShortcutSupport.keyCode(for: "42"), 42)
    XCTAssertEqual(ShortcutSupport.keyCode(for: "globe"), 63)
  }

  func testAKeyBindingNeedsOneTap() {
    for binding in [HotkeyManager.KeyBinding.fKey(0x69), .custom(40)] {
      let before = taps.count
      let manager = makeManager(binding)
      XCTAssertTrue(manager.start())
      XCTAssertEqual(taps.count, before + 1)
      manager.setTurnActive(true)
      XCTAssertTrue(taps[before].onHotkeyThread())
      XCTAssertTrue(taps[before].isEnabled)
      manager.stop()
    }
  }

  func testATimeoutRestoresEachTapToItsOwnState() throws {
    let manager = makeManager()
    XCTAssertTrue(manager.start())
    let (primary, secondary) = (taps[0], taps[1])
    let notice = try event(0)
    primary.timeOut(notice)
    XCTAssertTrue(primary.isEnabled)
    XCTAssertFalse(secondary.isEnabled, "an idle second tap stays off")
    manager.setTurnActive(true)
    secondary.timeOut(notice)
    XCTAssertTrue(secondary.isEnabled)
    manager.stop()
  }

  func testStopTearsDownOnTheHotkeyThreadAndSilencesQueuedEvents() throws {
    weak var released: HotkeyManager?
    var starts = 0
    try autoreleasepool {
      let manager = makeManager()
      released = manager
      manager.onKeyDown = { starts += 1 }
      XCTAssertTrue(manager.start())
      taps[0].send(.flagsChanged, try fn(pressed: true))
      // The press is queued for main, which is busy stopping the engine.
      manager.stop()
      XCTAssertFalse(manager.start(), "a stopped listener stays stopped")
    }
    drainMain()
    XCTAssertEqual(starts, 0)
    let gone = XCTNSPredicateExpectation(
      predicate: NSPredicate { _, _ in released == nil }, object: nil)
    wait(for: [gone], timeout: 10)
    for tap in taps {
      XCTAssertTrue(tap.isInvalidated)
      XCTAssertEqual(tap.callsFromOtherThreads, 0)
    }
  }

  func testStartStopAndTurnChangesUnderLoad() throws {
    let press = try fn(pressed: true)
    let release = try fn(pressed: false)
    for _ in 0..<20 {
      let first = taps.count
      let manager = makeManager()
      XCTAssertTrue(manager.start())
      let primary = taps[first]
      DispatchQueue.concurrentPerform(iterations: 4) { _ in
        primary.send(.flagsChanged, press)
        primary.send(.flagsChanged, release)
      }
      for active in [true, false, true] { manager.setTurnActive(active) }
      manager.resetToggle()
      manager.stop()
    }
    drainMain()
  }

  func testARefusedTapFailsTheStartAndLeavesNothingBehind() {
    XCTAssertFalse(makeManager(refusedTap: 0).start())
    XCTAssertTrue(taps.isEmpty)
    XCTAssertFalse(makeManager(refusedTap: 1).start())
    XCTAssertEqual(taps.count, 1)
    XCTAssertTrue(taps[0].isInvalidated)
  }

  func testCallbacksArriveOnMainWithTheTimeOfTheEvent() throws {
    let manager = makeManager()
    let released = expectation(description: "release delivered")
    manager.onKeyUp = { eventTime in
      XCTAssertTrue(Thread.isMainThread)
      XCTAssertEqual(eventTime, 5, accuracy: 1e-9)
      released.fulfill()
    }
    XCTAssertTrue(manager.start())
    taps[0].send(.flagsChanged, try fn(pressed: true))
    let release = try fn(pressed: false)
    release.timestamp = 5_000_000_000
    taps[0].send(.flagsChanged, release)
    wait(for: [released], timeout: 10)
    manager.stop()
  }

  func testToksOwnPasteIsNotTheUserTyping() throws {
    let manager = HotkeyManager.fixture(.fn)
    var chords = 0
    var cancels = 0
    manager.onChord = { chords += 1 }
    manager.onCancelKey = { cancels += 1 }
    manager.handleCGEvent(type: .flagsChanged, event: try fn(pressed: true))
    for keyCode in [CGKeyCode(9), HotkeyManager.escapeKeyCode] {
      let synthetic = try event(keyCode)
      synthetic.setIntegerValueField(
        .eventSourceUserData, value: TextInjector.syntheticEventMarker)
      manager.handleCGEvent(type: .keyDown, event: synthetic)
    }
    XCTAssertEqual(chords, 0)
    XCTAssertEqual(cancels, 0)
    manager.handleCGEvent(type: .keyDown, event: try event(9))
    XCTAssertEqual(chords, 1)
  }

  func testEscapeEndsAToggleTurnBeforeMainHearsOfIt() throws {
    let manager = HotkeyManager(binding: .fKey(0x69), mode: "toggle")
    var queued: [() -> Void] = []
    var log: [String] = []
    manager.deliver = { queued.append($0) }
    manager.onKeyDown = { log.append("start") }
    manager.onKeyUp = { _ in log.append("finish") }
    manager.onCancelKey = { log.append("cancel") }
    manager.fixturePress(true)
    manager.fixturePress(false)
    manager.handleCGEvent(type: .keyDown, event: try event(HotkeyManager.escapeKeyCode))
    manager.fixturePress(true)
    for callback in queued { callback() }
    XCTAssertEqual(log, ["start", "cancel", "start"])
  }

  func testALateResetDoesNotUndoANewerPress() {
    let manager = HotkeyManager(binding: .fKey(0x69), mode: "toggle")
    var queued: [() -> Void] = []
    var log: [String] = []
    manager.deliver = { queued.append($0) }
    manager.onKeyDown = { log.append("start") }
    manager.onKeyUp = { _ in log.append("finish") }
    func tap() {
      manager.fixturePress(true)
      manager.fixturePress(false)
    }
    tap()
    tap()
    tap()
    // Main has only heard about the first turn's finish when it resets.
    queued.removeFirst()()
    queued.removeFirst()()
    manager.resetToggle()
    tap()
    for callback in queued { callback() }
    XCTAssertEqual(log, ["start", "finish", "start", "finish"])
  }
}
