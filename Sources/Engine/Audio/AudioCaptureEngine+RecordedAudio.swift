// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

extension AudioCaptureEngine {
  /// Frees the finished turn's recording, which otherwise stays in memory until the next turn
  /// overwrites it. Does nothing while a recording is in progress.
  func releaseRecordedAudio() {
    lock.lock()
    defer { lock.unlock() }
    guard !isRecording else { return }
    recordedPCMData = Data()
  }
}
