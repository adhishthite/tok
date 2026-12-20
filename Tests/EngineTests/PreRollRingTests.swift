// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import XCTest

@testable import TokEngine

final class PreRollRingTests: XCTestCase {
  private func append(_ samples: [Int16], to ring: inout PreRollRing) {
    samples.withUnsafeBufferPointer { ring.append($0) }
  }

  func testTheRingKeepsTheNewestSamplesInOrderAcrossWraps() {
    for capacity in [1, 7, 64] {
      var ring = PreRollRing(capacity: capacity)
      var model: [Int16] = []
      var next: Int16 = 0
      for size in [1, 3, 0, 5, 64, 2, 63, 130, 7, 7, 7, 1] {
        let samples = (0..<size).map { _ -> Int16 in
          next += 1
          return next
        }
        append(samples, to: &ring)
        model = Array((model + samples).suffix(capacity))
        XCTAssertEqual(ring.samples, model)
        XCTAssertEqual(ring.count, model.count)
        XCTAssertEqual(ring.capacity, capacity, "storage never grows")
      }
      ring.removeAll()
      XCTAssertTrue(ring.isEmpty)
      append([9], to: &ring)
      XCTAssertEqual(ring.samples, [9])
    }
  }

  func testADisabledPreRollKeepsNothing() {
    var ring = PreRollRing(capacity: 0)
    append([1, 2, 3], to: &ring)
    XCTAssertTrue(ring.samples.isEmpty)
  }

  func testARecordingStartsWithTheWrappedPreRoll() {
    // 10 ms of pre-roll is 160 samples.
    let capture = AudioCaptureEngine(preRollMs: 10, chunkMs: 100)
    var streamed = Data()
    capture.onAudioChunk = { streamed.append($0) }
    let heard = (1...500).map { Int16($0) }
    capture.audioProcessingQueue.sync {
      for part in [heard[..<130], heard[130..<390], heard[390...]] {
        Array(part).withUnsafeBufferPointer { capture.receive($0) }
      }
      capture.startRecordingOnQueue()
    }
    let expected = Array(heard.suffix(160)).withUnsafeBytes { Data($0) }
    XCTAssertEqual(capture.recordedPCMData, expected)
    XCTAssertEqual(streamed, expected)
    XCTAssertEqual(capture.preRollMsUsedInTurn, 10)
    XCTAssertTrue(capture.preRollRing.isEmpty)
  }
}
