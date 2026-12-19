// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import XCTest

@testable import TokEngine

/// Audit F14. How long the trailing-capture wait may sleep before something other than new
/// audio could end it. New audio wakes it on its own, so nothing here polls.
final class PostRollFloorTests: XCTestCase {
  private let grace = 0.25
  private let floor = 0.06
  private let cap = 2.0
  private let stale = 0.2

  private func delay(_ now: Double, quietStart: Double?) -> Double {
    AudioCaptureEngine.postRollWakeDelay(
      now: now, entryTime: 0, quietStart: quietStart, graceSec: grace, minTrailSec: floor,
      maxTrailSec: cap, levelStaleAt: stale)
  }

  func testBankedQuietSleepsStraightToTheFloor() {
    // Quiet banked before the release already satisfies grace, so the only thing left is
    // the fixed floor: one sleep of exactly 60 ms, not three 25 ms polls.
    XCTAssertEqual(delay(0, quietStart: -0.3), 0.06, accuracy: 1e-9)
  }

  func testFloorSleepShrinksAsTheFloorApproaches() {
    XCTAssertEqual(delay(0.05, quietStart: -0.3), 0.01, accuracy: 1e-9)
    XCTAssertEqual(delay(0.0599, quietStart: -0.3), 0.0001, accuracy: 1e-9)
  }

  func testExitIsImmediateOnceGraceAndFloorAreBothMet() {
    XCTAssertEqual(delay(0.06, quietStart: -0.3), 0)
    XCTAssertEqual(delay(0.5, quietStart: 0.2), 0)
  }

  func testAnOpenQuietWindowSleepsToItsEnd() {
    XCTAssertEqual(delay(0.1, quietStart: 0.1), 0.25, accuracy: 1e-9)
    XCTAssertEqual(delay(0.3, quietStart: 0.2), 0.15, accuracy: 1e-9)
  }

  func testSpeechSleepsUntilItsLevelReadingGoesStale() {
    XCTAssertEqual(delay(0.1, quietStart: nil), 0.1, accuracy: 1e-9)
  }

  func testHardCapEndsTheWaitAndIsNeverOvershot() {
    XCTAssertEqual(delay(cap, quietStart: nil), 0)
    XCTAssertEqual(delay(cap + 0.5, quietStart: 0), 0)
    // A quiet window, or a level reading, that would outlast the cap: sleep only to the cap.
    XCTAssertEqual(delay(cap - 0.004, quietStart: cap - 0.01), 0.004, accuracy: 1e-9)
    XCTAssertEqual(
      AudioCaptureEngine.postRollWakeDelay(
        now: cap - 0.004, entryTime: 0, quietStart: nil, graceSec: grace, minTrailSec: floor,
        maxTrailSec: cap, levelStaleAt: cap + 1), 0.004, accuracy: 1e-9)
    // A floor that sits past the cap cannot extend the wait.
    XCTAssertEqual(
      AudioCaptureEngine.postRollWakeDelay(
        now: 0, entryTime: 0, quietStart: -1, graceSec: grace, minTrailSec: floor,
        maxTrailSec: 0.03, levelStaleAt: stale), 0.03, accuracy: 1e-9)
  }
}
