// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// The last `capacity` samples heard while idle. Storage is allocated once; appending writes
/// over the oldest samples and never moves the rest.
struct PreRollRing {
  private var storage: [Int16]
  private var start = 0
  private(set) var count = 0

  var capacity: Int { storage.count }
  var isEmpty: Bool { count == 0 }

  init(capacity: Int) {
    storage = [Int16](repeating: 0, count: max(0, capacity))
  }

  mutating func append(_ samples: UnsafeBufferPointer<Int16>) {
    guard capacity > 0, let base = samples.baseAddress, !samples.isEmpty else { return }
    // Only the newest `capacity` samples can survive.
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

  /// The buffered samples, oldest first.
  var samples: [Int16] {
    let first = min(count, capacity - start)
    return Array(storage[start..<(start + first)]) + Array(storage[0..<(count - first)])
  }

  /// Forgets the buffered samples and overwrites them, so idle audio does not outlive its use.
  mutating func removeAll() {
    if count > 0 {
      storage.withUnsafeMutableBufferPointer { $0.update(repeating: 0) }
    }
    start = 0
    count = 0
  }
}
