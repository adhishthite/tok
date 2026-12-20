// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Accelerate
import Foundation

/// Sum squares in Double to keep threshold decisions exact across buffer boundaries.
struct PCMAnalyzer {
  static let frameSamples = 320
  private static let fullScale = 32768.0
  private(set) var peak: Int32 = 0, chunkPeak: Int32 = 0
  private(set) var frameLevels: [Double] = []
  private(set) var sampleCount = 0
  private var drainedFrameCount = 0, partialCount = 0
  private var partialSum = 0.0
  private var scratch: [Double] = []
  init() {}
  /// An analyzer seeded with an existing clip summary.
  init(peak: Int32, frameLevels: [Double], sampleCount: Int) {
    (self.peak, chunkPeak, self.frameLevels, self.sampleCount) = (
      peak, peak, frameLevels, sampleCount
    )
  }
  mutating func reset() {
    (peak, chunkPeak, sampleCount, drainedFrameCount, partialSum, partialCount) = (0, 0, 0, 0, 0, 0)
    frameLevels.removeAll(keepingCapacity: true)
  }
  mutating func drainChunkPeak() -> Int32 {
    defer { chunkPeak = 0 }
    return chunkPeak
  }
  mutating func drainChunkFrameLevels() -> [Double] {
    defer { drainedFrameCount = frameLevels.count }
    return Array(frameLevels[drainedFrameCount...])
  }
  /// Adds a buffer and returns its own level in dBFS, with digital silence at one unit.
  @discardableResult mutating func append(_ samples: UnsafeBufferPointer<Int16>) -> Double {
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
          (partialSum, partialCount) = (0, 0)
        }
      }
    }
    peak = max(peak, Int32(magnitude))
    chunkPeak = max(chunkPeak, Int32(magnitude))
    sampleCount += count
    return 20 * log10(max((bufferSum / Double(count)).squareRoot(), 1) / Self.fullScale)
  }
  // All bytes are zero iff the first is zero and adjacent bytes agree. Works unaligned.
  static func hasNonZero(_ data: Data) -> Bool {
    data.withUnsafeBytes { bytes in
      guard let p = bytes.baseAddress, !bytes.isEmpty else { return false }
      return bytes[0] != 0 || (bytes.count > 1 && memcmp(p, p + 1, bytes.count - 1) != 0)
    }
  }
}

struct PreRollRing {
  private var storage: [Int16]
  private var start = 0
  private(set) var count = 0
  var capacity: Int { storage.count }
  var isEmpty: Bool { count == 0 }
  init(capacity: Int) { storage = [Int16](repeating: 0, count: max(0, capacity)) }

  mutating func append(_ samples: UnsafeBufferPointer<Int16>) {
    guard capacity > 0, let base = samples.baseAddress, !samples.isEmpty else { return }
    let kept = min(samples.count, capacity)
    let source = base + (samples.count - kept)
    let writeIndex = (start + count) % capacity
    let first = min(kept, capacity - writeIndex)
    storage.withUnsafeMutableBufferPointer { ring in
      let ringBase = ring.baseAddress!
      (ringBase + writeIndex).update(from: source, count: first)
      ringBase.update(from: source + first, count: kept - first)
    }
    let total = count + kept
    if total > capacity { start = (start + total - capacity) % capacity }
    count = min(total, capacity)
  }
  /// Buffered samples, oldest first.
  var samples: [Int16] {
    let first = min(count, capacity - start)
    return Array(storage[start..<(start + first)]) + Array(storage[0..<(count - first)])
  }
  /// Forgets buffered samples and zeroes storage so idle audio does not outlive its use.
  mutating func removeAll() {
    if count > 0 { storage.withUnsafeMutableBufferPointer { $0.update(repeating: 0) } }
    (start, count) = (0, 0)
  }
}

/// Ascending frame levels for room and speech percentiles; later frames merge without re-sorting.
struct SortedLevels {
  private(set) var values: [Double]
  init(_ levels: [Double]) {
    values = levels
    vDSP.sort(&values, sortOrder: .ascending)
  }

  mutating func merge(_ later: ArraySlice<Double>) {
    guard !later.isEmpty else { return }
    let added = SortedLevels(Array(later)).values
    var merged: [Double] = []
    merged.reserveCapacity(values.count + added.count)
    var left = values[...]
    var right = added[...]
    while let a = left.first, let b = right.first {
      merged.append(b < a ? right.removeFirst() : left.removeFirst())
    }
    merged.append(contentsOf: left)
    merged.append(contentsOf: right)
    values = merged
  }
  /// Linear interpolation between the two closest ranks. The list must not be empty.
  func percentile(_ fraction: Double) -> Double {
    let rank = fraction * Double(values.count - 1)
    let lower = Int(rank)
    let upper = min(lower + 1, values.count - 1)
    return values[lower] + (values[upper] - values[lower]) * (rank - Double(lower))
  }
}

struct CaptureFinalizeStats: Sendable {
  let exit: String
  let drainMs, trailWaitMs, bankedQuietMs: Double
  let quietResets: Int
  let trailPeakDb, noiseFloorDb, quietThresholdDb: Double?
}

struct CapturedAudio: Sendable {
  let pcmData: Data
  let duration: Double  // Hold only, excluding trailing capture.
  let chunkCount, capturedBytes: Int
  let peakDb: Double?
  let speechFrames: Int
  let interrupted: Bool
  let finalize: CaptureFinalizeStats
}
