// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation
import SQLite3
import XCTest

@testable import TokEngine

/// Build 15 stored TypeSafe judgments in `corrections.genuineness` and `transcriptions.jev_*`.
/// Opening such a database drops those columns and keeps every row.
final class HistoryStoreRetiredColumnsTests: XCTestCase {
  private static let retiredTranscriptionColumns: Set<String> = [
    "jev_filler", "jev_plausibility", "jev_register", "jev_language", "jev_model", "jev_ms",
    "jev_input_tokens",
  ]

  func testOpeningABuild15DatabaseDropsJudgmentColumnsAndKeepsRows() {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    var config = EngineConfiguration()
    config.historyDbPath = directory.appendingPathComponent("history.db").path

    makeBuild15Database(config)

    let reopened = HistoryStore(config: config)
    defer { reopened.close() }
    reopened.record(Self.turn("after upgrade"))
    reopened.recordCorrection(wrong: "cot", right: "Kot", appName: "Fixture")
    reopened.queue.sync {}

    XCTAssertTrue(
      columnNames(config.historyDbPath, table: "transcriptions")
        .isDisjoint(with: Self.retiredTranscriptionColumns))
    XCTAssertFalse(columnNames(config.historyDbPath, table: "corrections").contains("genuineness"))
    XCTAssertEqual(
      strings(config.historyDbPath, "SELECT text FROM transcriptions ORDER BY id"),
      [
        "seed", "after upgrade",
      ])
    XCTAssertEqual(
      strings(config.historyDbPath, "SELECT source FROM corrections ORDER BY id"),
      ["ax_readback", "ax_readback"])
  }

  func testLaunchCleanupDropsJudgmentColumnsWithoutAHistoryStore() {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    var config = EngineConfiguration()
    config.historyDbPath = directory.appendingPathComponent("history.db").path
    config.historyEnabled = false
    makeBuild15Database(config)

    HistoryRetiredColumns.removeIfPresent(configuration: config)

    XCTAssertTrue(
      columnNames(config.historyDbPath, table: "transcriptions")
        .isDisjoint(with: Self.retiredTranscriptionColumns))
    XCTAssertFalse(columnNames(config.historyDbPath, table: "corrections").contains("genuineness"))
    XCTAssertEqual(strings(config.historyDbPath, "SELECT text FROM transcriptions"), ["seed"])
    XCTAssertEqual(strings(config.historyDbPath, "SELECT source FROM corrections"), ["ax_readback"])
  }

  func testLaunchCleanupNeverCreatesADatabase() {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    var config = EngineConfiguration()
    config.historyDbPath = directory.appendingPathComponent("history.db").path

    HistoryRetiredColumns.removeIfPresent(configuration: config)

    XCTAssertFalse(FileManager.default.fileExists(atPath: config.historyDbPath))
  }

  /// A history database as build 15 left it: one row, the judgment columns filled, and one
  /// TypeSafe-confirmed correction.
  private func makeBuild15Database(_ config: EngineConfiguration) {
    let first = HistoryStore(config: config)
    first.record(Self.turn("seed"))
    first.queue.sync {}
    first.close()

    execute(
      config.historyDbPath,
      [
        "PRAGMA user_version = 0",
        "ALTER TABLE corrections ADD COLUMN genuineness REAL",
        "ALTER TABLE transcriptions ADD COLUMN jev_filler REAL",
        "ALTER TABLE transcriptions ADD COLUMN jev_plausibility REAL",
        "ALTER TABLE transcriptions ADD COLUMN jev_register TEXT",
        "ALTER TABLE transcriptions ADD COLUMN jev_language TEXT",
        "ALTER TABLE transcriptions ADD COLUMN jev_model TEXT",
        "ALTER TABLE transcriptions ADD COLUMN jev_ms INTEGER",
        "ALTER TABLE transcriptions ADD COLUMN jev_input_tokens INTEGER",
        "UPDATE transcriptions SET jev_filler = 0.1, jev_register = 'chat'",
        """
        INSERT INTO corrections (ts_utc, ts_epoch, session_id, wrong_text, right_text, source, genuineness)
        VALUES ('2026-09-26T00:00:00Z', 0, 's', 'cloud', 'Claude', 'ax_readback_jev', 0.9)
        """,
      ])
    XCTAssertTrue(
      columnNames(config.historyDbPath, table: "transcriptions")
        .isSuperset(of: Self.retiredTranscriptionColumns))
  }

  private static func turn(_ text: String) -> TurnRecord {
    TurnRecord(
      outcome: "success", text: text, charCount: text.count, wordCount: 1,
      transport: "Live", model: "fixture", isLiveRoute: true, fallbackReason: nil,
      audioSeconds: 1, firstTokenMs: nil, roundtripMs: 100, captureFinalizeMs: 0,
      injectMs: 0, totalMs: 100, injected: true, inputTokens: nil, outputTokens: nil,
      tokensMetered: false, costUSD: 0, languageCodes: "en-IN", smartMode: true,
      vadMode: "manual", error: nil, appBundleId: "fixture.app", appName: "Fixture",
      inputDevice: nil, inputTransport: nil, deliveryOutcome: "dispatched")
  }

  private func execute(_ path: String, _ statements: [String]) {
    var db: OpaquePointer?
    guard sqlite3_open(path, &db) == SQLITE_OK else { return XCTFail("could not open fixture") }
    defer { sqlite3_close(db) }
    for sql in statements {
      guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
        XCTFail("fixture SQL failed: \(String(cString: sqlite3_errmsg(db)))")
        return
      }
    }
  }

  private func columnNames(_ path: String, table: String) -> Set<String> {
    Set(strings(path, "SELECT name FROM pragma_table_info('\(table)')"))
  }

  private func strings(_ path: String, _ sql: String) -> [String] {
    var db: OpaquePointer?
    guard sqlite3_open(path, &db) == SQLITE_OK else { return [] }
    defer { sqlite3_close(db) }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
    defer { sqlite3_finalize(statement) }
    var result: [String] = []
    while sqlite3_step(statement) == SQLITE_ROW {
      result.append(sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? "")
    }
    return result
  }

  func testDroppedJudgmentsLeaveNoBytesInTheDatabaseOrItsJournal() throws {
    let marker = "retired-judgment-marker-7f3a"
    let cleanups: [(String, (EngineConfiguration) -> Any?)] = [
      (
        "open",
        { config in
          let store = HistoryStore(config: config)
          store.recordConnectionEvent(kind: "open", turnOpen: false, socketAgeS: nil)
          store.queue.sync {}
          return store  // Kept open, so closing cannot hide an unfinished checkpoint.
        }
      ),
      (
        "launch",
        { config in
          HistoryRetiredColumns.removeIfPresent(configuration: config)
          return nil
        }
      ),
    ]
    for (name, clean) in cleanups {
      let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
        UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: directory) }
      var config = EngineConfiguration()
      config.historyDbPath = directory.appendingPathComponent("history.db").path
      makeBuild15Database(config)
      execute(config.historyDbPath, ["UPDATE transcriptions SET jev_model = '\(marker)'"])
      let database = URL(fileURLWithPath: config.historyDbPath)
      XCTAssertNotNil(try Data(contentsOf: database).range(of: Data(marker.utf8)), name)

      let open = clean(config)
      for suffix in ["", "-wal"] {
        let bytes = try? Data(contentsOf: URL(fileURLWithPath: config.historyDbPath + suffix))
        XCTAssertNil(bytes?.range(of: Data(marker.utf8)), "\(name)\(suffix)")
      }
      (open as? HistoryStore)?.close()
    }
  }

  func testACheckpointBlockedByAReaderReportsFailure() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    var config = EngineConfiguration()
    config.historyDbPath = directory.appendingPathComponent("history.db").path
    makeBuild15Database(config)
    var (reader, writer): (OpaquePointer?, OpaquePointer?)
    XCTAssertEqual(sqlite3_open(config.historyDbPath, &reader), SQLITE_OK)
    XCTAssertEqual(sqlite3_open(config.historyDbPath, &writer), SQLITE_OK)
    defer {
      sqlite3_close(reader)
      sqlite3_close(writer)
    }
    sqlite3_exec(reader, "BEGIN; SELECT count(*) FROM transcriptions", nil, nil, nil)
    sqlite3_exec(writer, "UPDATE transcriptions SET text = 'changed'", nil, nil, nil)
    let database = try XCTUnwrap(writer)
    XCTAssertFalse(SQLiteConnection.checkpoint(database))
    sqlite3_exec(reader, "COMMIT", nil, nil, nil)
    XCTAssertTrue(SQLiteConnection.checkpoint(database))
  }

  func testClearWithBlockedReaderRetriesCheckpointAndTruncatesWAL() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    var config = EngineConfiguration()
    config.historyDbPath = directory.appendingPathComponent("history.db").path
    let marker = "blocked-wal-secret-marker-9c4e"
    let writer = HistoryStore(config: config)
    writer.record(Self.turn(marker))
    writer.queue.sync {}
    writer.close()

    let dbURL = URL(fileURLWithPath: config.historyDbPath)
    let walURL = URL(fileURLWithPath: config.historyDbPath + "-wal")
    XCTAssertNotNil(try Data(contentsOf: dbURL).range(of: Data(marker.utf8)))

    var reader: OpaquePointer?
    XCTAssertEqual(sqlite3_open(config.historyDbPath, &reader), SQLITE_OK)
    defer { sqlite3_close(reader) }
    XCTAssertEqual(
      sqlite3_exec(reader, "BEGIN; SELECT count(*) FROM transcriptions", nil, nil, nil), SQLITE_OK)

    let repository = HistoryRepository(path: config.historyDbPath)
    try await repository.clear()
    XCTAssertTrue(repository.needsSecureCheckpoint)
    let remaining = try await repository.count()
    XCTAssertEqual(remaining, 0)
    XCTAssertTrue(repository.needsSecureCheckpoint)

    XCTAssertEqual(sqlite3_exec(reader, "COMMIT", nil, nil, nil), SQLITE_OK)
    let deadline = ContinuousClock.now + .seconds(2)
    while repository.needsSecureCheckpoint && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(25))
    }
    XCTAssertFalse(repository.needsSecureCheckpoint)
    if let walBytes = try? Data(contentsOf: walURL) {
      XCTAssertEqual(walBytes.count, 0, "WAL must be truncated after secure checkpoint retry")
      XCTAssertNil(walBytes.range(of: Data(marker.utf8)))
    }
    XCTAssertNil(try Data(contentsOf: dbURL).range(of: Data(marker.utf8)))
  }

  func testNonBlockingSecureCheckpointRestoresInstanceBusyTimeout() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let dbPath = directory.appendingPathComponent("history.db").path
    let customTimeout: Int32 = 750
    let connection = SQLiteConnection(path: dbPath, busyTimeoutMs: customTimeout)
    defer { connection.close(checkpoint: nil) }
    let db = try XCTUnwrap(try connection.open(create: true, readOnlyAllowed: false))
    connection.noteSecureCheckpointResult(false)
    XCTAssertTrue(connection.retryPendingSecureCheckpoint(nonBlocking: true))

    var statement: OpaquePointer?
    XCTAssertEqual(sqlite3_prepare_v2(db, "PRAGMA busy_timeout;", -1, &statement, nil), SQLITE_OK)
    defer { sqlite3_finalize(statement) }
    XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
    XCTAssertEqual(sqlite3_column_int(statement, 0), customTimeout)
  }
}
