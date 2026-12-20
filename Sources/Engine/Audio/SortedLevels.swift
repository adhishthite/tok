// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Accelerate

/// A clip's frame levels in ascending order, for the percentiles that estimate room and speech.
/// Frames that arrive later are merged in, so finishing a turn never sorts the clip twice.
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
    var left = 0
    var right = 0
    while left < values.count, right < added.count {
      if added[right] < values[left] {
        merged.append(added[right])
        right += 1
      } else {
        merged.append(values[left])
        left += 1
      }
    }
    merged.append(contentsOf: values[left...])
    merged.append(contentsOf: added[right...])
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
