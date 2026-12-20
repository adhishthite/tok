// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation
import XCTest

@testable import TokEngine

extension AudioCaptureEngine {
  func fixtureConversionFailure() {
    audioProcessingQueue.sync {
      lock.lock()
      isRecording = true
      turnInterrupted = false
      lock.unlock()
      discardFailedBuffer()
      check(turnInterrupted, "single conversion failure invalidates captured audio")
      isRecording = false
    }
  }

  func fixtureInterruptedCapture() {
    audioProcessingQueue.sync {
      lock.lock()
      isRecording = true
      turnInterrupted = true
      recordingStartTime = ProcessInfo.processInfo.systemUptime - 1
      setRecordedPCMLocked(Data(count: 32000))
      lock.unlock()
    }
  }
}

extension AudioCaptureEngine {
  func fixtureRejectedCapture(silent: Bool) {
    audioProcessingQueue.sync {
      lock.lock()
      isRecording = true
      turnInterrupted = false
      recordingStartTime = ProcessInfo.processInfo.systemUptime - (silent ? 1 : 0.01)
      setRecordedPCMLocked(Data(count: silent ? 32000 : 320))
      analyzer = PCMAnalyzer(
        peak: 0, frameLevels: silent ? [-120] : [], sampleCount: silent ? 16000 : 0)
      lock.unlock()
    }
  }
}

extension AudioCaptureEngine {
  /// A finished hold with enough speech energy to pass the silent-clip gate.
  func fixtureSpokenCapture(seconds: Double) {
    audioProcessingQueue.sync {
      lock.lock()
      isRecording = true
      turnInterrupted = false
      recordingStartTime = ProcessInfo.processInfo.systemUptime - seconds
      setRecordedPCMLocked(Data(count: Int(seconds * 32000)))
      analyzer = PCMAnalyzer(
        peak: 16000, frameLevels: Array(repeating: -20, count: Int(seconds * 50)),
        sampleCount: Int(seconds * 16000))
      lock.unlock()
    }
  }
}
