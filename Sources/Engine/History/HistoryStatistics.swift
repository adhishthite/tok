// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

public struct HistoryStatistics: Sendable {
  public let count: Int
  public let words: Int
  public let cost: Double
  public let medianMs: Double?
  public let p95Ms: Double?
  public var unpricedCleanupCount: Int = 0
  /// Dictations whose transcription cost comes from token counts the service reported, and
  /// those whose cost was estimated from the audio length instead.
  public var meteredCount: Int = 0
  public var unmeteredCount: Int = 0
  public static let empty = HistoryStatistics(
    count: 0, words: 0, cost: 0, medianMs: nil, p95Ms: nil)
}
