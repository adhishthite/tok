// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

/// Turns the usageMetadata messages of one live session into per-turn counts. The service
/// reports cumulative session counts, so a turn's usage is the difference from the counts at
/// its start. A count that shrinks cannot be cumulative, so from then on the reported value is
/// read as the turn's own. Not synchronized: the owner guards it with its own lock.
struct LiveUsageMeter {
  private struct Counter {
    var last = 0
    var baseline = 0
    var reportedThisTurn = false

    func turnValue(perTurn: Bool) -> Int? {
      guard reportedThisTurn else { return nil }
      return max(0, perTurn ? last : last - baseline)
    }
  }

  private var input = Counter()
  private var output = Counter()
  private var total = Counter()
  private(set) var countsArePerTurn = false

  /// The current turn's counts, or nil when the server reported nothing new for it.
  var turnUsage: LiveTokenUsage? {
    let usage = LiveTokenUsage(
      inputTokens: input.turnValue(perTurn: countsArePerTurn),
      outputTokens: output.turnValue(perTurn: countsArePerTurn),
      totalTokens: total.turnValue(perTurn: countsArePerTurn))
    let counts = [usage.inputTokens, usage.outputTokens, usage.totalTokens]
    return counts.contains { ($0 ?? 0) > 0 } ? usage : nil
  }

  /// The output count under either name the service has used for it, so a rename does not
  /// silently drop the metered value.
  static func outputCount(in usage: [String: Any]) -> Int? {
    (usage["responseTokenCount"] as? Int) ?? (usage["candidatesTokenCount"] as? Int)
  }

  mutating func record(_ usage: [String: Any]) {
    record(usage["promptTokenCount"] as? Int, in: \.input)
    record(Self.outputCount(in: usage), in: \.output)
    record(usage["totalTokenCount"] as? Int, in: \.total)
  }

  /// A new turn on the same session. Per-turn counts do not carry over, so a turn the server
  /// reports nothing for records nothing instead of repeating the previous turn's numbers.
  mutating func startTurn() {
    for counter in [\Self.input, \Self.output, \Self.total] {
      if countsArePerTurn { self[keyPath: counter].last = 0 }
      self[keyPath: counter].baseline = self[keyPath: counter].last
      self[keyPath: counter].reportedThisTurn = false
    }
  }

  /// A new session counts from zero.
  mutating func startSession() {
    input = Counter()
    output = Counter()
    total = Counter()
  }

  private mutating func record(_ value: Int?, in counter: WritableKeyPath<Self, Counter>) {
    guard let value else { return }
    if value < self[keyPath: counter].last { countsArePerTurn = true }
    self[keyPath: counter].last = value
    self[keyPath: counter].reportedThisTurn = true
  }
}
