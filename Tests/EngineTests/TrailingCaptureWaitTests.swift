// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import XCTest

@testable import TokEngine

/// The wait after key-up. Upper bounds are far below the configured waits, so they prove an
/// early wake without depending on how busy the machine is.
final class TrailingCaptureWaitTests: XCTestCase {
  private func makeCapture() -> AudioCaptureEngine {
    let capture = AudioCaptureEngine(silenceFlushMs: 0)
    capture.lifecycle = MicrophoneLifecycle(
      rebuild: { true }, stop: {}, running: { true }, interrupted: { _ in })
    capture.fixtureSpokenCapture(seconds: 1)
    return capture
  }

  private func stop(_ capture: AudioCaptureEngine, grace: Int, maximum: Int) -> CapturedAudio {
    capture.stopRecording(
      gracePeriodMs: grace, minTrailMs: 0, maxTrailMs: maximum, silenceThresholdDb: -40)
  }

  /// Runs the wait on another queue, then `interrupt` once it is under way.
  private func interrupted(
    grace: Int, maximum: Int, by interrupt: (AudioCaptureEngine) -> Void
  ) -> CapturedAudio? {
    let capture = makeCapture()
    var result: CapturedAudio?
    let done = expectation(description: "capture finished")
    DispatchQueue.global(qos: .userInteractive).async {
      result = self.stop(capture, grace: grace, maximum: maximum)
      done.fulfill()
    }
    Thread.sleep(forTimeInterval: 0.05)
    interrupt(capture)
    wait(for: [done], timeout: 30)
    return result
  }

  func testACancelWakesBothKindsOfWait() throws {
    for maximum in [20_000, 40_000] {
      let capture = try XCTUnwrap(
        interrupted(grace: 20_000, maximum: maximum) { $0.cancelTrailingCapture() })
      XCTAssertEqual(capture.finalize.exit, "cancelled")
      XCTAssertLessThan(capture.finalize.trailWaitMs, 10_000)
    }
  }

  func testACancelBeforeTheWaitIsNotLost() {
    let capture = makeCapture()
    capture.cancelTrailingCapture()
    XCTAssertEqual(stop(capture, grace: 20_000, maximum: 20_000).finalize.exit, "cancelled")
    // The next recording starts clean.
    capture.audioProcessingQueue.sync { capture.startRecordingOnQueue() }
    XCTAssertEqual(stop(capture, grace: 5, maximum: 5).finalize.exit, "fixed")
  }

  func testALostBufferEndsTheWait() throws {
    let capture = try XCTUnwrap(
      interrupted(grace: 20_000, maximum: 40_000) { capture in
        capture.audioProcessingQueue.sync { capture.discardFailedBuffer() }
      })
    XCTAssertTrue(capture.interrupted)
    XCTAssertEqual(capture.finalize.exit, "interrupted")
    XCTAssertLessThan(capture.finalize.trailWaitMs, 10_000)
  }

  func testSpeechAfterReleaseExtendsTheWaitAndIsKept() throws {
    let loud = [Int16](repeating: 8_000, count: 320)
    let capture = try XCTUnwrap(
      interrupted(grace: 300, maximum: 20_000) { capture in
        for _ in 0..<10 {
          capture.audioProcessingQueue.sync {
            loud.withUnsafeBufferPointer { capture.receive($0) }
          }
          Thread.sleep(forTimeInterval: 0.02)
        }
      })
    XCTAssertEqual(capture.capturedBytes, 32_000 + 10 * 640)
    XCTAssertGreaterThanOrEqual(capture.finalize.quietResets, 1)
    // The feed lasts 200 ms after a 50 ms start, and a full quiet window follows it.
    XCTAssertGreaterThanOrEqual(capture.finalize.trailWaitMs, 500)
    XCTAssertLessThan(capture.finalize.trailWaitMs, 15_000)
  }

  func testTheWaitNeverOutlastsItsAdvertisedMaximum() {
    XCTAssertEqual(AudioCaptureEngine.fixedPostRollMs(gracePeriodMs: 250, maxTrailMs: 100), 100)
    XCTAssertEqual(AudioCaptureEngine.fixedPostRollMs(gracePeriodMs: 250, maxTrailMs: 250), 250)
    XCTAssertEqual(
      AudioCaptureEngine.fixedPostRollMs(gracePeriodMs: 250, maxTrailMs: 0), 250,
      "zero turns adaptation off and keeps the quiet window")
    let capture = stop(makeCapture(), grace: 20_000, maximum: 40)
    XCTAssertEqual(capture.finalize.exit, "fixed")
    XCTAssertGreaterThanOrEqual(capture.finalize.trailWaitMs, 40)
    XCTAssertLessThan(capture.finalize.trailWaitMs, 10_000)
  }

  func testOnlyALongRecordingGivesItsStorageBack() {
    let limit = AudioCaptureEngine.maxRetainedRecordingBytes
    XCTAssertEqual(limit, 1_048_576)
    var long = Data(count: limit + 1)
    XCTAssertTrue(AudioCaptureEngine.recycleRecording(&long))
    XCTAssertTrue(long.isEmpty)
    var short = Data(count: limit)
    XCTAssertFalse(AudioCaptureEngine.recycleRecording(&short))
    XCTAssertTrue(short.isEmpty)
  }
}
