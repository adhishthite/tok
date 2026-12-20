// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

/// What the service reported for one live turn after that turn settled. Raw API counts, nil
/// when not reported. The cost is nil unless both counts are known.
struct TurnUsage: Sendable {
  let inputTokens: Int?
  let outputTokens: Int?
  let transcriptionCostUSD: Double?

  var isMetered: Bool { inputTokens != nil && outputTokens != nil }

  func priced(using prices: HotSettings?) -> TurnUsage {
    guard let prices, let inputTokens, let outputTokens else { return self }
    return TurnUsage(
      inputTokens: inputTokens, outputTokens: outputTokens,
      transcriptionCostUSD: prices.transcriptionCostUSD(
        inputTokens: inputTokens, outputTokens: outputTokens, isLiveRoute: true))
  }

  /// Replaces the transcription usage of a record that is not stored yet. The cleanup usage is
  /// kept, and a cleanup that ran without a known cost keeps the total unknown.
  func apply(to record: inout TurnRecord) {
    record.inputTokens = inputTokens
    record.outputTokens = outputTokens
    record.tokensMetered = isMetered
    guard let transcriptionCostUSD else { return }
    record.transcriptionCostUSD = transcriptionCostUSD
    if let cleanup = record.postProcessing {
      record.costUSD = cleanup.costUSD.map { transcriptionCostUSD + $0 }
    } else {
      record.costUSD = transcriptionCostUSD
    }
  }
}
