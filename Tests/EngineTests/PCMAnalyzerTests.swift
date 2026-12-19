// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import XCTest

@testable import TokEngine

/// The vector analysis against the scalar loop it replaced. The comparisons are exact: a level
/// that differs in its last bit could move a quiet or speech decision.
final class PCMAnalyzerTests: XCTestCase {
  private struct Scalar {
    var peak: Int32 = 0
    var frameLevels: [Double] = []
    var bufferLevels: [Double] = []
    private var sum = 0.0
    private var count = 0

    mutating func append(_ samples: [Int16]) {
      var bufferSum = 0.0
      for sample in samples {
        peak = max(peak, abs(Int32(sample)))
        let normalized = Double(sample) / 32768
        sum += normalized * normalized
        bufferSum += Double(sample) * Double(sample)
        count += 1
        if count == 320 {
          frameLevels.append(20 * log10(max((sum / 320).squareRoot(), 1e-9)))
          sum = 0
          count = 0
        }
      }
      bufferLevels.append(
        20 * log10(max((bufferSum / Double(samples.count)).squareRoot(), 1) / 32768))
    }
  }

  private func buffers() -> [[Int16]] {
    var generator = SystemRandomNumberGenerator()
    var result: [[Int16]] = [
      [Int16](repeating: 0, count: 700), [Int16](repeating: .min, count: 641),
      [Int16](repeating: .max, count: 1), [.min], [1, -1, 0],
    ]
    for amplitude in [2, 40, 330, 3_300, 32_767] {
      for size in [1, 319, 320, 321, 341, 1024, 4800] {
        let range = Int16(-amplitude)...Int16(amplitude)
        result.append((0..<size).map { _ in Int16.random(in: range, using: &generator) })
      }
    }
    return result.shuffled()
  }

  func testEveryLevelMatchesTheScalarLoopExactly() {
    for _ in 0..<5 {
      var scalar = Scalar()
      var vector = PCMAnalyzer()
      var levels: [Double] = []
      var total = 0
      for buffer in buffers() {
        scalar.append(buffer)
        levels.append(buffer.withUnsafeBufferPointer { vector.append($0) })
        total += buffer.count
      }
      XCTAssertEqual(vector.peak, scalar.peak)
      XCTAssertEqual(vector.frameLevels, scalar.frameLevels)
      XCTAssertEqual(levels, scalar.bufferLevels)
      XCTAssertEqual(vector.sampleCount, total)
      for threshold in [-55.0, -40, -36, -20] {
        XCTAssertEqual(
          vector.frameLevels.filter { $0 > threshold }.count,
          scalar.frameLevels.filter { $0 > threshold }.count)
      }
      vector.reset()
      XCTAssertEqual(vector.peak, 0)
      XCTAssertTrue(vector.frameLevels.isEmpty)
    }
  }

  func testAnEmptyBufferChangesNothing() {
    var analyzer = PCMAnalyzer()
    XCTAssertEqual([Int16]().withUnsafeBufferPointer { analyzer.append($0) }, 20 * log10(1 / 32768))
    XCTAssertEqual(analyzer.sampleCount, 0)
  }

  func testMergedLevelsEqualASortOfTheWholeClip() {
    for split in [0, 1, 50, 99, 100] {
      let levels = (0..<100).map { _ in Double.random(in: -90...0) }
      var merged = SortedLevels(Array(levels[..<split]))
      merged.merge(levels[split...])
      XCTAssertEqual(merged.values, levels.sorted())
    }
  }
}
