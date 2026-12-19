// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import XCTest

@testable import Tok
@testable import TokEngine

final class HistoryCostLabelTests: XCTestCase {
  private func statistics(metered: Int, unmetered: Int, unpriced: Int = 0) -> HistoryStatistics {
    HistoryStatistics(
      count: metered + unmetered, words: 0, cost: 0, medianMs: nil, p95Ms: nil,
      unpricedCleanupCount: unpriced, meteredCount: metered, unmeteredCount: unmetered)
  }

  func testTheTotalSaysWhereItsCostsCameFrom() {
    XCTAssertEqual(
      HistoryCostLabel.summary(statistics(metered: 3, unmetered: 0)),
      "Estimated from reported usage and configured token prices.")
    XCTAssertEqual(
      HistoryCostLabel.summary(statistics(metered: 0, unmetered: 3)),
      "Estimated from audio length and configured token prices. No usage was reported.")
    XCTAssertEqual(
      HistoryCostLabel.summary(statistics(metered: 2, unmetered: 1)),
      "Reported usage covers 2 of 3 dictations. The rest is estimated from audio length.")
    XCTAssertTrue(
      HistoryCostLabel.summary(statistics(metered: 1, unmetered: 0, unpriced: 1))
        .hasSuffix("Some cleanup requests did not report usage and are not included."))
  }

  func testOneEntryIsLabelledByItsOwnMetering() {
    XCTAssertEqual(HistoryCostLabel.total(metered: true), "Cost (metered)")
    XCTAssertEqual(HistoryCostLabel.total(metered: false), "Estimated cost (from audio length)")
    XCTAssertEqual(HistoryCostLabel.transcription(metered: true), "Transcription cost")
    XCTAssertEqual(
      HistoryCostLabel.transcription(metered: false), "Transcription cost (estimated)")
  }
}
