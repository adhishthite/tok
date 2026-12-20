// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import TokEngine

/// Wording that says where a cost came from: token counts the service reported, or an estimate
/// from the audio length when it reported none.
enum HistoryCostLabel {
  static func total(metered: Bool) -> String {
    metered ? "Cost (metered)" : "Estimated cost (from audio length)"
  }

  static func transcription(metered: Bool) -> String {
    metered ? "Transcription cost" : "Transcription cost (estimated)"
  }

  /// The tooltip of the History cost total.
  static func summary(_ statistics: HistoryStatistics) -> String {
    let basis: String
    if statistics.unmeteredCount == 0 {
      basis = "Estimated from reported usage and configured token prices."
    } else if statistics.meteredCount == 0 {
      basis = "Estimated from audio length and configured token prices. No usage was reported."
    } else {
      basis =
        "Reported usage covers \(statistics.meteredCount) of \(statistics.count) dictations. "
        + "The rest is estimated from audio length."
    }
    guard statistics.unpricedCleanupCount > 0 else { return basis }
    return basis + " Some cleanup requests did not report usage and are not included."
  }
}
