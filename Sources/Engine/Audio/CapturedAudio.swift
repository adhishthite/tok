// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// A finished recording and what was measured while it was made.
struct CapturedAudio: Sendable {
  let pcmData: Data
  /// The true hold length, without the trailing capture after release.
  let duration: Double
  let chunkCount: Int
  /// Audio captured while the key was held, without pre-roll or the silence flush.
  let capturedBytes: Int
  let peakDb: Double?
  let speechFrames: Int
  let interrupted: Bool
  let finalize: CaptureFinalizeStats
}
