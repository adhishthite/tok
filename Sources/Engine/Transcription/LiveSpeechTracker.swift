// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Levels of the audio one hybrid-VAD turn has sent, so the client can tell whether anything was
/// said after the service finalized its text. Not synchronized: the owner guards it with its own
/// lock.
struct LiveSpeechTracker {
  /// 20 ms at 16 kHz, the frame size the capture engine measures levels with.
  private static let frameSamples = 320
  /// Below the capture engine's own quiet line on purpose: reading room tone as speech costs a
  /// wait, reading a soft last word as quiet costs the word.
  private static let quietDb = -50.0
  private static let roomMarginDb = 8.0
  /// A key click is shorter than this many frames, a word is not.
  private static let minSpeechFrames = 3
  /// Audio sent shortly before a final arrived can be speech the service had not read yet.
  private static let finalLatencyFrames = 15

  private var frames: [Double] = []
  /// Position to ask `hasSpeech(after:)` about later.
  var position: Int { frames.count }

  mutating func append(_ levels: [Double]) { frames.append(contentsOf: levels) }

  /// The level of each 20 ms frame in dBFS. Digital zeros are synthetic padding, not the room,
  /// so they are left out rather than dragging the room estimate down.
  static func levels(pcm: Data) -> [Double] {
    pcm.withUnsafeBytes { raw in
      let count = raw.count / 2
      return stride(from: 0, to: count, by: frameSamples).compactMap { start in
        let end = min(count, start + frameSamples)
        var sumSquares = 0.0
        for index in start..<end {
          let sample = Int16(
            littleEndian: raw.loadUnaligned(fromByteOffset: index * 2, as: Int16.self))
          sumSquares += Double(sample) * Double(sample)
        }
        guard sumSquares > 0 else { return nil }
        return 20 * log10((sumSquares / Double(end - start)).squareRoot() / 32768)
      }
    }
  }

  /// Whether speech was sent after a final that arrived at `position`.
  func hasSpeech(after position: Int) -> Bool {
    let line = AudioCaptureEngine.quietThresholdDb(
      frames: frames, configuredDb: Self.quietDb, marginDb: Self.roomMarginDb)
    let recent = frames.dropFirst(max(0, position - Self.finalLatencyFrames))
    return recent.count(where: { $0 > line }) >= Self.minSpeechFrames
  }
}
