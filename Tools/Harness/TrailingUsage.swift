// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Usage the Live client reports after a turn has already completed, by the turn's token.
final class TrailingUsage: @unchecked Sendable {
  private let condition = NSCondition()
  private var counts: [UUID: (input: Int?, output: Int?)] = [:]

  func record(turn: UUID, input: Int?, output: Int?) {
    condition.lock()
    counts[turn] = (input, output)
    condition.broadcast()
    condition.unlock()
  }

  /// The turn's latest counts, as soon as both are known or at the timeout. Reading them removes
  /// them, so a long run does not keep every finished turn.
  func wait(for turn: UUID, timeout: TimeInterval) -> (input: Int?, output: Int?)? {
    let deadline = Date(timeIntervalSinceNow: timeout)
    condition.lock()
    defer { condition.unlock() }
    while counts[turn]?.input == nil || counts[turn]?.output == nil {
      guard condition.wait(until: deadline) else { break }
    }
    return counts.removeValue(forKey: turn)
  }
}
