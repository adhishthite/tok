// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Accelerate

/// Peak, loudness, and 20 ms frame levels of a 16 kHz mono stream, computed in one pass.
///
/// The work is in double precision on purpose. Squares of 16-bit samples and their sums are
/// whole numbers far below 2^53, so a Double holds them exactly and the vector sum equals the
/// scalar one bit for bit, whatever order it adds in. Every quiet and speech decision that
/// compares these levels with a threshold is therefore the one the scalar loop would make.
struct PCMAnalyzer {
  /// 20 ms at 16 kHz.
  static let frameSamples = 320
  private static let fullScale = 32768.0

  /// Largest sample magnitude so far.
  private(set) var peak: Int32 = 0
  /// Level of each finished 20 ms frame in dBFS. Framing continues across buffers.
  private(set) var frameLevels: [Double] = []
  private(set) var sampleCount = 0
  private var partialSum = 0.0
  private var partialCount = 0
  private var scratch: [Double] = []

  init() {}

  /// An analyzer that already heard a clip.
  init(peak: Int32, frameLevels: [Double], sampleCount: Int) {
    self.peak = peak
    self.frameLevels = frameLevels
    self.sampleCount = sampleCount
  }

  mutating func reset() {
    peak = 0
    frameLevels.removeAll(keepingCapacity: true)
    sampleCount = 0
    partialSum = 0
    partialCount = 0
  }

  /// Adds a buffer and returns its own level in dBFS, with digital silence at one unit.
  @discardableResult
  mutating func append(_ samples: UnsafeBufferPointer<Int16>) -> Double {
    guard let base = samples.baseAddress, !samples.isEmpty else {
      return 20 * log10(1 / Self.fullScale)
    }
    let count = samples.count
    if scratch.count < count { scratch = [Double](repeating: 0, count: count) }
    var bufferSum = 0.0
    var magnitude = 0.0
    scratch.withUnsafeMutableBufferPointer { converted in
      let values = converted.baseAddress!
      vDSP_vflt16D(base, 1, values, 1, vDSP_Length(count))
      vDSP_maxmgvD(values, 1, &magnitude, vDSP_Length(count))
      var offset = 0
      while offset < count {
        let length = min(Self.frameSamples - partialCount, count - offset)
        var sum = 0.0
        vDSP_svesqD(values + offset, 1, &sum, vDSP_Length(length))
        bufferSum += sum
        partialSum += sum
        partialCount += length
        offset += length
        if partialCount == Self.frameSamples {
          let rms = (partialSum / (Self.fullScale * Self.fullScale) / Double(Self.frameSamples))
            .squareRoot()
          frameLevels.append(20 * log10(max(rms, 1e-9)))
          partialSum = 0
          partialCount = 0
        }
      }
    }
    peak = max(peak, Int32(magnitude))
    sampleCount += count
    return 20 * log10(max((bufferSum / Double(count)).squareRoot(), 1) / Self.fullScale)
  }
}
