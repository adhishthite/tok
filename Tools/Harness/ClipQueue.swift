// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// The clips of one run in seeded random order, handed out to parallel workers.
final class ClipQueue {
  struct Item {
    let index: Int
    let clip: HarnessClip
    let repeatIndex: Int
  }

  let count: Int
  private let lock = NSLock()
  private var items: [Item]
  private var stopped = false

  init(clips: [HarnessClip], repeats: Int, seed: UInt64) {
    var rng = SeededGenerator(seed: seed)
    var planned: [Item] = []
    for repeatIndex in 0..<repeats {
      for clip in clips.shuffled(using: &rng) {
        planned.append(Item(index: planned.count, clip: clip, repeatIndex: repeatIndex))
      }
    }
    count = planned.count
    items = planned.reversed()
  }

  func next() -> Item? {
    lock.lock()
    defer { lock.unlock() }
    return stopped ? nil : items.popLast()
  }

  func stop() {
    lock.lock()
    stopped = true
    lock.unlock()
  }
}
