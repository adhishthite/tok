// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import SQLite3
import XCTest

@testable import TokEngine

/// The usage and cost columns of one history row.
struct StoredUsage: Equatable {
  var input: Int?
  var output: Int?
  var metered: Bool
  var transcriptionCost: Double?
  var cleanupCost: Double?
  var totalCost: Double?
}

extension HistoryStore {
  /// The stored usage of every row with this text, oldest first, read behind every queued write.
  func fixtureUsage(text: String) throws -> [StoredUsage] {
    try queue.sync {
      let db = try XCTUnwrap(self.db)
      let sql = """
        SELECT input_tokens, output_tokens, tokens_metered, transcription_cost_usd,
          post_process_cost_usd, cost_usd
        FROM transcriptions WHERE text=? ORDER BY id
        """
      var stmt: OpaquePointer?
      defer { sqlite3_finalize(stmt) }
      XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &stmt, nil), SQLITE_OK)
      sqlite3_bind_text(stmt, 1, text, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
      func number(_ column: Int32) -> Double? {
        sqlite3_column_type(stmt, column) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, column)
      }
      var rows: [StoredUsage] = []
      while sqlite3_step(stmt) == SQLITE_ROW {
        rows.append(
          StoredUsage(
            input: number(0).map { Int($0) }, output: number(1).map { Int($0) },
            metered: sqlite3_column_int(stmt, 2) == 1, transcriptionCost: number(3),
            cleanupCost: number(4), totalCost: number(5)))
      }
      return rows
    }
  }
}
