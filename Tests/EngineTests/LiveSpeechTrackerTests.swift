// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation
import XCTest

@testable import TokEngine

final class LiveSpeechTrackerTests: XCTestCase {
  func testLevelsAreMeasuredPerFrameAndSkipDigitalSilence() {
    var pcm = Data()
    for _ in 0..<320 {
      withUnsafeBytes(of: Int16(3277).littleEndian) { pcm.append(contentsOf: $0) }
    }
    pcm.append(Data(count: 640))
    let levels = LiveSpeechTracker.levels(pcm: pcm)
    XCTAssertEqual(levels.count, 1)
    XCTAssertEqual(levels[0], -20, accuracy: 0.1)
    XCTAssertEqual(LiveSpeechTracker.levels(pcm: Data()), [])
  }

  func testSpeechAfterAPositionIsFound() {
    var tracker = LiveSpeechTracker()
    tracker.append(Array(repeating: -20, count: 40) + Array(repeating: -65, count: 40))
    let position = tracker.position
    tracker.append(Array(repeating: -65, count: 10))
    XCTAssertFalse(tracker.hasSpeech(after: position))
    tracker.append([-20, -20])
    XCTAssertFalse(tracker.hasSpeech(after: position), "a key click is not speech")
    tracker.append([-20])
    XCTAssertTrue(tracker.hasSpeech(after: position))
  }

  func testSpeechJustBeforeTheFinalCounts() {
    var tracker = LiveSpeechTracker()
    tracker.append(Array(repeating: -65, count: 40) + Array(repeating: -20, count: 5))
    XCTAssertTrue(
      tracker.hasSpeech(after: tracker.position), "the service may not have read it yet")
  }

  func testANoisyRoomIsNotSpeech() {
    var tracker = LiveSpeechTracker()
    tracker.append(Array(repeating: -38, count: 60) + Array(repeating: -12, count: 60))
    tracker.append(Array(repeating: -38, count: 30))
    let position = tracker.position
    tracker.append(Array(repeating: -38, count: 10))
    XCTAssertFalse(tracker.hasSpeech(after: position))
  }
}
