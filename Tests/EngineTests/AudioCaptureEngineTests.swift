// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import XCTest

@testable import TokEngine

final class AudioCaptureEngineTests: XCTestCase {
  func testCapturedAudioOnlyStreamsChunksWithNonzeroSamples() {
    let capture = AudioCaptureEngine()
    var streamed: [Data] = []
    capture.onAudioChunk = { streamed.append($0) }
    capture.streamCapturedAudio(Data())
    capture.streamCapturedAudio(Data(count: 3200))
    let speech = Data([0, 0, 0, 128])
    capture.streamCapturedAudio(speech)
    XCTAssertEqual(streamed, [speech])
  }

  func testMutedAndMissingPeakBothReachTheSilenceGate() throws {
    for hasSamples in [false, true] {
      let capture = AudioCaptureEngine()
      capture.fixtureRejectedCapture(silent: hasSamples)
      capture.recordedPCMData = Data(count: 32000)
      var streamed: [Data] = []
      capture.onAudioChunk = { streamed.append($0) }
      let result = capture.stopRecording(
        gracePeriodMs: 0, minTrailMs: 0, maxTrailMs: 0, silenceThresholdDb: -40)
      XCTAssertEqual(result.capturedBytes, 32000)
      XCTAssertLessThan(try XCTUnwrap(result.peakDb), -70)
      XCTAssertEqual(result.speechFrames, 0)
      XCTAssertTrue(streamed.isEmpty)
    }
  }
}
