// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import Foundation
import XCTest

@testable import TokEngine

final class KeyPressDispatcherTests: XCTestCase {
  func testDefaultConfigurationUsesUserInteractiveQueueAndTenMillisecondHold() {
    let dispatcher = KeyPressDispatcher()
    XCTAssertEqual(dispatcher.queue.qos.qosClass, .userInteractive)
    XCTAssertEqual(dispatcher.keyHoldDuration, 0.010, accuracy: 0.0001)
  }

  func testPasteAndModifierReleaseEventsKeepSuppressionZeroAndMarker() throws {
    let source = try XCTUnwrap(CGEventSource(stateID: .hidSystemState))
    source.localEventsSuppressionInterval = 0.25
    let (down, up) = try XCTUnwrap(KeyPressDispatcher.pasteEvents(source: source))
    XCTAssertEqual(source.localEventsSuppressionInterval, 0)
    XCTAssertEqual(down.type, .keyDown)
    XCTAssertEqual(up.type, .keyUp)
    XCTAssertEqual(down.flags, .maskCommand)
    XCTAssertEqual(up.flags, .maskCommand)
    XCTAssertEqual(
      down.getIntegerValueField(.eventSourceUserData), TextInjector.syntheticEventMarker)
    XCTAssertEqual(
      up.getIntegerValueField(.eventSourceUserData), TextInjector.syntheticEventMarker)

    source.localEventsSuppressionInterval = 0.25
    let release = try XCTUnwrap(KeyPressDispatcher.modifierReleaseEvent(source: source))
    XCTAssertEqual(source.localEventsSuppressionInterval, 0)
    XCTAssertEqual(release.type, .flagsChanged)
    XCTAssertEqual(release.flags, [])
    XCTAssertEqual(
      release.getIntegerValueField(.eventSourceUserData), TextInjector.syntheticEventMarker)
  }

  func testAsyncDispatchPostsBalancedKeyUpOnDedicatedSerialQueue() {
    let queue = DispatchQueue(label: "com.adhishthite.tok.test.keypress", qos: .userInteractive)
    let lock = NSLock()
    var events: [String] = []
    var scheduledDelays: [TimeInterval] = []
    var scheduledWork: [() -> Void] = []
    let scheduled = expectation(description: "hold timer scheduled")
    let completed = expectation(description: "dispatch completed")
    var outcome: KeyPressDispatcher.Outcome?

    let dispatcher = KeyPressDispatcher(
      queue: queue,
      schedule: { delay, work in
        lock.lock()
        scheduledDelays.append(delay)
        scheduledWork.append(work)
        lock.unlock()
        scheduled.fulfill()
      },
      isModifierPhysicallyHeld: { false },
      postKeyDown: {
        dispatchPrecondition(condition: .onQueue(queue))
        lock.lock()
        events.append("down")
        lock.unlock()
        return true
      },
      postKeyUp: {
        dispatchPrecondition(condition: .onQueue(queue))
        lock.lock()
        events.append("up")
        lock.unlock()
      },
      postModifierRelease: {
        dispatchPrecondition(condition: .onQueue(queue))
        lock.lock()
        events.append("modifierRelease")
        lock.unlock()
      }
    )

    dispatcher.dispatchPaste(
      shouldPost: {
        dispatchPrecondition(condition: .onQueue(queue))
        return true
      },
      completion: { result in
        outcome = result
        completed.fulfill()
      }
    )

    wait(for: [scheduled], timeout: 2.0)
    XCTAssertEqual(scheduledDelays, [0.010])
    lock.lock()
    let beforeTimer = events
    let fire = scheduledWork.removeFirst()
    lock.unlock()
    XCTAssertEqual(beforeTimer, ["down"])

    fire()
    wait(for: [completed], timeout: 2.0)
    XCTAssertEqual(outcome, .dispatched)
    XCTAssertEqual(events, ["down", "up"])
  }

  func testCancelAfterKeyDownBalancesKeyUpOnQueueWithoutSpuriousModifierRelease() {
    let queue = DispatchQueue(
      label: "com.adhishthite.tok.test.keypress.cancel", qos: .userInteractive)
    let lock = NSLock()
    var events: [String] = []
    var fireTimer: (() -> Void)?
    let scheduled = expectation(description: "hold timer scheduled")
    let completed = expectation(description: "cancelled dispatch completed")
    var outcome: KeyPressDispatcher.Outcome?

    let dispatcher = KeyPressDispatcher(
      queue: queue,
      schedule: { _, work in
        lock.lock()
        fireTimer = work
        lock.unlock()
        scheduled.fulfill()
      },
      isModifierPhysicallyHeld: { false },
      postKeyDown: {
        dispatchPrecondition(condition: .onQueue(queue))
        lock.lock()
        events.append("down")
        lock.unlock()
        return true
      },
      postKeyUp: {
        dispatchPrecondition(condition: .onQueue(queue))
        lock.lock()
        events.append("up")
        lock.unlock()
      },
      postModifierRelease: {
        dispatchPrecondition(condition: .onQueue(queue))
        lock.lock()
        events.append("modifierRelease")
        lock.unlock()
      }
    )

    let token = dispatcher.dispatchPaste { result in
      outcome = result
      completed.fulfill()
    }

    wait(for: [scheduled], timeout: 2.0)
    dispatcher.cancel(token)
    wait(for: [completed], timeout: 2.0)

    // Firing the stale timer afterwards must be a no-op.
    fireTimer?()
    XCTAssertEqual(outcome, .cancelled)
    XCTAssertEqual(events, ["down", "up"])
  }

  func testSyntheticModifierReleaseHonorsPhysicalModifierStateOnCancel() {
    for physicallyHeld in [false, true] {
      let queue = DispatchQueue(
        label: "com.adhishthite.tok.test.keypress.mod.\(physicallyHeld)", qos: .userInteractive)
      let lock = NSLock()
      var events: [String] = []
      let scheduled = expectation(description: "scheduled")
      let completed = expectation(description: "completed")
      var outcome: KeyPressDispatcher.Outcome?

      let dispatcher = KeyPressDispatcher(
        queue: queue,
        schedule: { _, _ in scheduled.fulfill() },
        isModifierPhysicallyHeld: { physicallyHeld },
        postKeyDown: {
          dispatchPrecondition(condition: .onQueue(queue))
          lock.lock()
          events.append("down")
          lock.unlock()
          return true
        },
        postKeyUp: {
          dispatchPrecondition(condition: .onQueue(queue))
          lock.lock()
          events.append("up")
          lock.unlock()
        },
        postModifierRelease: {
          dispatchPrecondition(condition: .onQueue(queue))
          lock.lock()
          events.append("modifierRelease")
          lock.unlock()
        }
      )

      let token = dispatcher.dispatchPaste(syntheticModifierDown: true) { result in
        outcome = result
        completed.fulfill()
      }
      wait(for: [scheduled], timeout: 2.0)
      dispatcher.cancel(token)
      wait(for: [completed], timeout: 2.0)

      XCTAssertEqual(outcome, .cancelled)
      if physicallyHeld {
        XCTAssertEqual(events, ["down", "up"], "must not release physically held Command")
      } else {
        XCTAssertEqual(events, ["down", "up", "modifierRelease"])
      }
    }
  }

  func testShouldPostFalseCancelsWithoutPostingKeyEvents() {
    var events: [String] = []
    let completed = expectation(description: "shouldPost cancelled")
    var outcome: KeyPressDispatcher.Outcome?

    let dispatcher = KeyPressDispatcher(
      schedule: { _, work in work() },
      postKeyDown: {
        events.append("down")
        return true
      },
      postKeyUp: { events.append("up") },
      postModifierRelease: { events.append("modifierRelease") }
    )

    dispatcher.dispatchPaste(
      shouldPost: { false },
      completion: { result in
        outcome = result
        completed.fulfill()
      }
    )

    wait(for: [completed], timeout: 2.0)
    XCTAssertEqual(outcome, .cancelled)
    XCTAssertTrue(events.isEmpty)
  }

  func testReentrantCancelDuringShouldPostAndKeyDownDoNotDeadlock() {
    let queue = DispatchQueue(
      label: "com.adhishthite.tok.test.keypress.reentrant", qos: .userInteractive)

    // Cancel during shouldPost posts nothing.
    var shouldPostEvents: [String] = []
    var shouldPostToken: UUID?
    let shouldPostDone = expectation(description: "reentrant shouldPost cancel")
    var shouldPostOutcome: KeyPressDispatcher.Outcome?
    var shouldPostDispatcher: KeyPressDispatcher!
    shouldPostDispatcher = KeyPressDispatcher(
      queue: queue,
      postKeyDown: {
        shouldPostEvents.append("down")
        return true
      },
      postKeyUp: { shouldPostEvents.append("up") }
    )
    shouldPostToken = shouldPostDispatcher.dispatchPaste(
      shouldPost: {
        if let token = shouldPostToken {
          shouldPostDispatcher.cancel(token)
        }
        return true
      },
      completion: { result in
        shouldPostOutcome = result
        shouldPostDone.fulfill()
      }
    )
    wait(for: [shouldPostDone], timeout: 2.0)
    XCTAssertEqual(shouldPostOutcome, .cancelled)
    XCTAssertTrue(shouldPostEvents.isEmpty)

    // Cancel during postKeyDown balances key-up on the serial queue without scheduling a timer.
    let lock = NSLock()
    var events: [String] = []
    var token: UUID?
    var scheduleCalled = false
    let completed = expectation(description: "reentrant keyDown cancel")
    var outcome: KeyPressDispatcher.Outcome?
    var dispatcher: KeyPressDispatcher!
    dispatcher = KeyPressDispatcher(
      queue: queue,
      schedule: { _, _ in
        lock.lock()
        scheduleCalled = true
        lock.unlock()
      },
      isModifierPhysicallyHeld: { false },
      postKeyDown: {
        dispatchPrecondition(condition: .onQueue(queue))
        lock.lock()
        events.append("down")
        let activeToken = token
        lock.unlock()
        if let activeToken = activeToken {
          dispatcher.cancel(activeToken)
        }
        return true
      },
      postKeyUp: {
        dispatchPrecondition(condition: .onQueue(queue))
        lock.lock()
        events.append("up")
        lock.unlock()
      },
      postModifierRelease: {
        dispatchPrecondition(condition: .onQueue(queue))
        lock.lock()
        events.append("modifierRelease")
        lock.unlock()
      }
    )
    token = dispatcher.dispatchPaste(syntheticModifierDown: true) { result in
      outcome = result
      completed.fulfill()
    }
    wait(for: [completed], timeout: 2.0)
    XCTAssertEqual(outcome, .cancelled)
    XCTAssertFalse(scheduleCalled)
    XCTAssertEqual(events, ["down", "up", "modifierRelease"])
  }

  func testKeyDownFailureSkipsKeyUpAndModifierRelease() {
    var events: [String] = []
    let completed = expectation(description: "failed dispatch completed")
    var outcome: KeyPressDispatcher.Outcome?

    let dispatcher = KeyPressDispatcher(
      schedule: { _, work in work() },
      postKeyDown: {
        events.append("downFail")
        return false
      },
      postKeyUp: { events.append("up") },
      postModifierRelease: { events.append("modifierRelease") }
    )

    dispatcher.dispatchPaste(syntheticModifierDown: true) { result in
      outcome = result
      completed.fulfill()
    }

    wait(for: [completed], timeout: 2.0)
    XCTAssertEqual(outcome, .failed)
    XCTAssertEqual(events, ["downFail"])
  }

  func testCancelAllReleasesActiveOnQueueAndCancelsQueuedWithoutEvents() {
    let queue = DispatchQueue(
      label: "com.adhishthite.tok.test.keypress.cancelall", qos: .userInteractive)
    let lock = NSLock()
    var events: [String] = []
    var outcomes: [KeyPressDispatcher.Outcome] = []
    let scheduled = expectation(description: "first scheduled")
    let bothCompleted = expectation(description: "both completed")
    bothCompleted.expectedFulfillmentCount = 2

    let dispatcher = KeyPressDispatcher(
      queue: queue,
      schedule: { _, _ in scheduled.fulfill() },
      isModifierPhysicallyHeld: { false },
      postKeyDown: {
        dispatchPrecondition(condition: .onQueue(queue))
        lock.lock()
        events.append("down")
        lock.unlock()
        return true
      },
      postKeyUp: {
        dispatchPrecondition(condition: .onQueue(queue))
        lock.lock()
        events.append("up")
        lock.unlock()
      },
      postModifierRelease: {
        dispatchPrecondition(condition: .onQueue(queue))
        lock.lock()
        events.append("modifierRelease")
        lock.unlock()
      }
    )

    dispatcher.dispatchPaste(syntheticModifierDown: true) { result in
      lock.lock()
      outcomes.append(result)
      lock.unlock()
      bothCompleted.fulfill()
    }
    dispatcher.dispatchPaste(syntheticModifierDown: true) { result in
      lock.lock()
      outcomes.append(result)
      lock.unlock()
      bothCompleted.fulfill()
    }

    wait(for: [scheduled], timeout: 2.0)
    dispatcher.cancelAll()
    wait(for: [bothCompleted], timeout: 2.0)

    XCTAssertEqual(outcomes, [.cancelled, .cancelled])
    XCTAssertEqual(events, ["down", "up", "modifierRelease"])
  }

  func testDispatchesExecuteSerially() {
    let lock = NSLock()
    var events: [String] = []
    var pendingTimers: [() -> Void] = []
    let firstScheduled = expectation(description: "first scheduled")
    let secondScheduled = expectation(description: "second scheduled")
    let firstCompleted = expectation(description: "first completed")
    let secondCompleted = expectation(description: "second completed")
    var callIndex = 0

    let dispatcher = KeyPressDispatcher(
      schedule: { _, work in
        lock.lock()
        pendingTimers.append(work)
        let count = pendingTimers.count
        lock.unlock()
        if count == 1 {
          firstScheduled.fulfill()
        } else if count == 2 {
          secondScheduled.fulfill()
        }
      },
      postKeyDown: {
        lock.lock()
        callIndex += 1
        events.append("down-\(callIndex)")
        lock.unlock()
        return true
      },
      postKeyUp: {
        lock.lock()
        events.append("up-\(callIndex)")
        lock.unlock()
      }
    )

    dispatcher.dispatchPaste { _ in firstCompleted.fulfill() }
    dispatcher.dispatchPaste { _ in secondCompleted.fulfill() }

    wait(for: [firstScheduled], timeout: 2.0)
    XCTAssertEqual(events, ["down-1"])

    lock.lock()
    let timer1 = pendingTimers[0]
    lock.unlock()
    timer1()

    wait(for: [firstCompleted, secondScheduled], timeout: 2.0)
    XCTAssertEqual(events, ["down-1", "up-1", "down-2"])

    lock.lock()
    let timer2 = pendingTimers[1]
    lock.unlock()
    timer2()

    wait(for: [secondCompleted], timeout: 2.0)
    XCTAssertEqual(events, ["down-1", "up-1", "down-2", "up-2"])
  }
}
