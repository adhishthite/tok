// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation
import SQLite3
import XCTest

@testable import TokEngine

final class HistorySchemaTests: XCTestCase {
  func testFreshDatabaseHasAll85ColumnsPragmasAndUserVersion1() throws {
    let dir = try makeTempDirectory()
    var config = EngineConfiguration()
    config.historyDbPath = dir.appendingPathComponent("history.db").path
    let store = HistoryStore(config: config)
    defer { store.close() }

    store.record(Self.turn("fresh"))
    store.queue.sync {}

    try store.queue.sync {
      let db = try XCTUnwrap(store.db)
      XCTAssertEqual(try HistorySchema.userVersion(of: db), 1)
      let transcriptionCols = try HistorySchema.columnNames(of: "transcriptions", in: db)
      XCTAssertEqual(HistorySchema.transcriptionColumns.count, 85)
      XCTAssertEqual(HistorySchema.requiredTranscriptionColumnNames.count, 85)
      XCTAssertEqual(transcriptionCols, HistorySchema.requiredTranscriptionColumnNames)

      let correctionCols = try HistorySchema.columnNames(of: "corrections", in: db)
      XCTAssertTrue(correctionCols.contains("build_id"))

      let eventCols = try HistorySchema.columnNames(of: "connection_events", in: db)
      XCTAssertEqual(eventCols, HistorySchema.requiredConnectionEventColumnNames)
      XCTAssertFalse(HistoryRetiredColumns.hasAny(in: db))

      XCTAssertEqual(scalarInt(db, "PRAGMA busy_timeout;"), 2000)
      XCTAssertEqual(scalarText(db, "PRAGMA journal_mode;"), "wal")
      // 2 == SQLITE_PRAGMA synchronous=FULL.
      XCTAssertEqual(scalarInt(db, "PRAGMA synchronous;"), 2)
    }
  }

  func testPartialLegacyDatabaseMigratesWithoutLosingRows() async throws {
    let dir = try makeTempDirectory()
    let path = dir.appendingPathComponent("history.db").path
    execute(
      path,
      [
        """
        CREATE TABLE transcriptions (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          ts_utc TEXT NOT NULL,
          ts_epoch REAL NOT NULL,
          session_id TEXT NOT NULL,
          outcome TEXT NOT NULL,
          text TEXT,
          char_count INTEGER NOT NULL DEFAULT 0,
          word_count INTEGER NOT NULL DEFAULT 0,
          transport TEXT,
          model TEXT,
          is_live_route INTEGER,
          cost_usd REAL,
          error TEXT
        );
        """,
        """
        INSERT INTO transcriptions (ts_utc, ts_epoch, session_id, outcome, text, char_count, word_count, cost_usd)
        VALUES ('2026-01-01T00:00:00Z', 10, 'old', 'success', 'legacy row', 10, 2, 0.25);
        """,
        """
        CREATE TABLE corrections (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          ts_utc TEXT NOT NULL,
          ts_epoch REAL NOT NULL,
          session_id TEXT NOT NULL,
          wrong_text TEXT NOT NULL,
          right_text TEXT NOT NULL
        );
        """,
        """
        INSERT INTO corrections (ts_utc, ts_epoch, session_id, wrong_text, right_text)
        VALUES ('2026-01-01T00:00:00Z', 10, 'old', 'teh', 'the');
        """,
      ])

    let repository = HistoryRepository(path: path)
    let rows = try await repository.entries()
    XCTAssertEqual(rows.map(\.text), ["legacy row"])
    XCTAssertEqual(rows.first?.transcriptionCost, 0.25)

    let db = try openSQLite(path)
    defer { sqlite3_close(db) }
    XCTAssertEqual(try HistorySchema.userVersion(of: db), 1)
    XCTAssertEqual(
      try HistorySchema.columnNames(of: "transcriptions", in: db),
      HistorySchema.requiredTranscriptionColumnNames)
    XCTAssertTrue(try HistorySchema.columnNames(of: "corrections", in: db).contains("build_id"))
    XCTAssertEqual(
      try HistorySchema.columnNames(of: "connection_events", in: db),
      HistorySchema.requiredConnectionEventColumnNames)
    XCTAssertFalse(HistoryRetiredColumns.hasAny(in: db))
    XCTAssertEqual(scalarInt(db, "SELECT COUNT(*) FROM corrections;"), 1)
  }

  func testFull85ColumnV0SkipsAltersAndVersion1SkipsMigration() throws {
    let dir = try makeTempDirectory()
    let path = dir.appendingPathComponent("history.db").path
    var config = EngineConfiguration()
    config.historyDbPath = path
    let seedStore = HistoryStore(config: config)
    seedStore.record(Self.turn("already full"))
    seedStore.queue.sync {}
    seedStore.close()

    let db = try openSQLite(path)
    defer { sqlite3_close(db) }
    XCTAssertEqual(sqlite3_exec(db, "PRAGMA user_version = 0;", nil, nil, nil), SQLITE_OK)

    let v0Trace = try trace(db) { try HistorySchema.migrate(db) }
    XCTAssertFalse(
      v0Trace.contains { $0.uppercased().contains("ALTER TABLE") },
      "full 85-column v0 database should not issue any ALTER TABLE statements: \(v0Trace)")
    XCTAssertEqual(try HistorySchema.userVersion(of: db), 1)

    let v1Trace = try trace(db) { try HistorySchema.migrate(db) }
    XCTAssertFalse(v1Trace.contains { $0.uppercased().contains("ALTER TABLE") })
    XCTAssertFalse(v1Trace.contains { $0.uppercased().contains("CREATE TABLE") })
    XCTAssertFalse(v1Trace.contains { $0.uppercased().contains("TABLE_INFO") })
    XCTAssertEqual(scalarText(db, "SELECT text FROM transcriptions;"), "already full")
  }

  func testRetiredColumnsRemovedBeforeUserVersion1() async throws {
    let dir = try makeTempDirectory()
    let path = dir.appendingPathComponent("history.db").path
    var config = EngineConfiguration()
    config.historyDbPath = path
    let seedStore = HistoryStore(config: config)
    seedStore.record(Self.turn("kept"))
    seedStore.queue.sync {}
    seedStore.close()

    execute(
      path,
      [
        "ALTER TABLE corrections ADD COLUMN genuineness REAL",
        "ALTER TABLE transcriptions ADD COLUMN jev_filler REAL",
        "ALTER TABLE transcriptions ADD COLUMN jev_model TEXT",
        """
        INSERT INTO corrections (ts_utc, ts_epoch, session_id, wrong_text, right_text, source, genuineness)
        VALUES ('2026-09-26T00:00:00Z', 1, 's', 'cloud', 'Claude', 'ax_readback_jev', 0.9)
        """,
        "PRAGMA user_version = 0;",
      ])

    let repository = HistoryRepository(path: path)
    let rows = try await repository.entries()
    XCTAssertEqual(rows.map(\.text), ["kept"])

    let db = try openSQLite(path)
    defer { sqlite3_close(db) }
    XCTAssertFalse(HistoryRetiredColumns.hasAny(in: db))
    XCTAssertEqual(try HistorySchema.userVersion(of: db), 1)
    XCTAssertEqual(scalarText(db, "SELECT source FROM corrections;"), "ax_readback")
  }

  func testMigrationFailureRollsBackSchemaAndKeepsUserVersion0() throws {
    let dir = try makeTempDirectory()
    let path = dir.appendingPathComponent("history.db").path
    execute(
      path,
      [
        """
        CREATE TABLE transcriptions (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          ts_utc TEXT NOT NULL,
          ts_epoch REAL NOT NULL,
          session_id TEXT NOT NULL,
          outcome TEXT NOT NULL,
          text TEXT
        );
        """,
        "CREATE VIEW connection_events AS SELECT 1 AS id;",
        "PRAGMA user_version = 0;",
      ])

    let db = try openSQLite(path)
    defer { sqlite3_close(db) }
    do {
      try HistorySchema.migrate(db)
      XCTFail("Expected migration to fail when connection_events is a view")
    } catch let error as HistoryRepositoryError {
      XCTAssertEqual(error, .queryFailed)
    }

    XCTAssertEqual(try HistorySchema.userVersion(of: db), 0)
    XCTAssertEqual(
      try HistorySchema.columnNames(of: "transcriptions", in: db),
      Set(["id", "ts_utc", "ts_epoch", "session_id", "outcome", "text"]))
  }

  func testReadOnlyDatabaseServesReadsWithoutMigrationOrVersionBump() async throws {
    let dir = try makeTempDirectory()
    let path = dir.appendingPathComponent("history.db").path
    var config = EngineConfiguration()
    config.historyDbPath = path
    let seedStore = HistoryStore(config: config)
    seedStore.record(Self.turn("readable"))
    seedStore.queue.sync {}
    seedStore.close()

    // Reset to rollback journal mode and user_version = 0 before making the file read-only.
    execute(path, ["PRAGMA journal_mode=DELETE;", "PRAGMA user_version = 0;"])
    try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path) }

    let repository = HistoryRepository(path: path)
    let rows = try await repository.entries()
    XCTAssertEqual(rows.map(\.text), ["readable"])
    let count = try await repository.count()
    XCTAssertEqual(count, 1)
    let stats = try await repository.statistics(since: Date(timeIntervalSince1970: 0))
    XCTAssertEqual(stats.count, 1)

    do {
      try await repository.clear()
      XCTFail("Expected read-only mutation to fail")
    } catch let error as HistoryRepositoryError {
      XCTAssertEqual(error, .databaseUnavailable)
    }

    var roHandle: OpaquePointer?
    XCTAssertEqual(
      sqlite3_open_v2(path, &roHandle, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
    defer { sqlite3_close(roHandle) }
    XCTAssertEqual(try HistorySchema.userVersion(of: XCTUnwrap(roHandle)), 0)
  }

  func testSQLiteFileIdentityDetectsReplacementAndMissingFiles() throws {
    let dir = try makeTempDirectory()
    let firstURL = dir.appendingPathComponent("first.db")
    let secondURL = dir.appendingPathComponent("second.db")
    XCTAssertNil(SQLiteFileIdentity(url: firstURL))
    XCTAssertNil(SQLiteFileIdentity(url: URL(string: "https://example.com/db")!))

    try Data("a".utf8).write(to: firstURL)
    let firstByPath = try XCTUnwrap(SQLiteFileIdentity(path: firstURL.path))
    let firstByURL = try XCTUnwrap(SQLiteFileIdentity(url: firstURL))
    XCTAssertEqual(firstByPath, firstByURL)

    try Data("b".utf8).write(to: secondURL)
    let second = try XCTUnwrap(SQLiteFileIdentity(url: secondURL))
    XCTAssertNotEqual(firstByPath, second)

    try FileManager.default.removeItem(at: firstURL)
    try FileManager.default.moveItem(at: secondURL, to: firstURL)
    let replaced = try XCTUnwrap(SQLiteFileIdentity(url: firstURL))
    XCTAssertNotEqual(firstByPath, replaced)
    XCTAssertEqual(replaced, second)
  }

  func testStaleSidecarCleanupLeavesReplacementSidecarsInPlace() throws {
    let directory = try makeTempDirectory()
    let database = directory.appendingPathComponent("history.db").path
    let wal = URL(fileURLWithPath: database + "-wal")
    let shm = URL(fileURLWithPath: database + "-shm")
    let replacement = directory.appendingPathComponent("replacement-wal")
    let old = Data("old".utf8)
    let new = Data("replacement".utf8)
    try old.write(to: wal)
    try old.write(to: shm)
    let sidecars = SQLiteFileSidecars(path: database)
    try new.write(to: replacement)
    XCTAssertEqual(rename(replacement.path, wal.path), 0)

    try sidecars.removeIfUnchanged()
    XCTAssertEqual(try Data(contentsOf: wal), new)
    XCTAssertFalse(FileManager.default.fileExists(atPath: shm.path))
  }

  func testRepositoryReopensWhenDatabaseFileIsReplacedOrDeleted() async throws {
    let dir = try makeTempDirectory()
    let pathA = dir.appendingPathComponent("history.db").path
    let pathB = dir.appendingPathComponent("replacement.db").path

    var configA = EngineConfiguration()
    configA.historyDbPath = pathA
    let storeA = HistoryStore(config: configA)
    storeA.record(Self.turn("from A"))
    storeA.queue.sync {}
    storeA.close()

    var configB = EngineConfiguration()
    configB.historyDbPath = pathB
    let storeB = HistoryStore(config: configB)
    storeB.record(Self.turn("from B"))
    storeB.record(Self.turn("second from B"))
    storeB.queue.sync {}
    storeB.close()

    let repository = HistoryRepository(path: pathA)
    let initial = try await repository.entries()
    XCTAssertEqual(initial.map(\.text), ["from A"])

    try FileManager.default.removeItem(atPath: pathA)
    try? FileManager.default.removeItem(atPath: pathA + "-wal")
    try? FileManager.default.removeItem(atPath: pathA + "-shm")
    try FileManager.default.moveItem(atPath: pathB, toPath: pathA)
    for suffix in ["-wal", "-shm"] where FileManager.default.fileExists(atPath: pathB + suffix) {
      try FileManager.default.moveItem(atPath: pathB + suffix, toPath: pathA + suffix)
    }

    let afterReplace = try await repository.entries()
    XCTAssertEqual(Set(afterReplace.map(\.text)), Set(["from B", "second from B"]))
    let count = try await repository.count()
    XCTAssertEqual(count, 2)

    try FileManager.default.removeItem(atPath: pathA)
    let afterDelete = try await repository.entries()
    XCTAssertTrue(afterDelete.isEmpty)
  }

  func testHistoryStoreReopensOnReplacementAndClearsCachedBindings() throws {
    let dir = try makeTempDirectory()
    let path = dir.appendingPathComponent("history.db").path
    let replacementPath = dir.appendingPathComponent("replacement.db").path
    var config = EngineConfiguration()
    config.historyDbPath = path
    let store = HistoryStore(config: config)
    defer { store.close() }

    let tokenFromA = UUID()
    var rich = Self.turn("rich")
    rich.error = "sample-error"
    rich.fallbackReason = "timeout"
    rich.inputTokens = 10
    rich.outputTokens = 5
    rich.tokensMetered = true
    store.record(rich, token: tokenFromA)
    store.record(Self.turn("sparse"))
    store.recordCorrection(wrong: "foo", right: "Foo", appName: "Mail")
    store.recordCorrection(wrong: "bar", right: "Bar", appName: "")
    store.recordConnectionEvent(kind: "open", turnOpen: true, socketAgeS: 12.5)
    store.recordConnectionEvent(kind: "park", turnOpen: false, socketAgeS: nil)
    store.queue.sync {}

    let dbA = try openSQLite(path)
    XCTAssertEqual(
      scalarText(dbA, "SELECT error FROM transcriptions WHERE text='rich';"), "sample-error")
    XCTAssertTrue(isNull(dbA, "SELECT error FROM transcriptions WHERE text='sparse';"))
    XCTAssertTrue(isNull(dbA, "SELECT fallback_reason FROM transcriptions WHERE text='sparse';"))
    XCTAssertTrue(isNull(dbA, "SELECT input_tokens FROM transcriptions WHERE text='sparse';"))
    XCTAssertEqual(
      scalarText(dbA, "SELECT app_name FROM corrections WHERE wrong_text='foo';"), "Mail")
    XCTAssertTrue(isNull(dbA, "SELECT app_name FROM corrections WHERE wrong_text='bar';"))
    XCTAssertFalse(isNull(dbA, "SELECT socket_age_s FROM connection_events WHERE kind='open';"))
    XCTAssertTrue(isNull(dbA, "SELECT socket_age_s FROM connection_events WHERE kind='park';"))
    sqlite3_close(dbA)

    // Seed replacement DB with one live row at id=1 so a stale tokenFromA update would hit it.
    var replacementConfig = EngineConfiguration()
    replacementConfig.historyDbPath = replacementPath
    let seedB = HistoryStore(config: replacementConfig)
    seedB.record(Self.turn("seed B"))
    seedB.queue.sync {}
    seedB.close()

    XCTAssertEqual(rename(replacementPath, path), 0)

    store.updateTurnUsage(
      token: tokenFromA,
      usage: TurnUsage(inputTokens: 99, outputTokens: 88, transcriptionCostUSD: 9))
    store.record(Self.turn("after replace"))
    store.queue.sync {}

    let dbB = try openSQLite(path)
    defer { sqlite3_close(dbB) }
    XCTAssertEqual(scalarInt(dbB, "SELECT COUNT(*) FROM transcriptions;"), 2)
    XCTAssertTrue(isNull(dbB, "SELECT input_tokens FROM transcriptions WHERE text='seed B';"))
    XCTAssertEqual(
      scalarText(dbB, "SELECT text FROM transcriptions WHERE id=2;"), "after replace")
  }

  private func makeTempDirectory() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
    return dir
  }

  private func openSQLite(_ path: String) throws -> OpaquePointer {
    var db: OpaquePointer?
    guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let handle = db
    else {
      if let db { sqlite3_close(db) }
      throw HistoryRepositoryError.databaseUnavailable
    }
    return handle
  }

  private func execute(_ path: String, _ statements: [String]) {
    var db: OpaquePointer?
    guard sqlite3_open(path, &db) == SQLITE_OK, let handle = db else {
      if let db { sqlite3_close(db) }
      return XCTFail("could not open fixture")
    }
    defer { sqlite3_close(handle) }
    for sql in statements {
      guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
        XCTFail("fixture SQL failed: \(String(cString: sqlite3_errmsg(handle)))")
        return
      }
    }
  }

  private func trace(_ db: OpaquePointer, _ body: () throws -> Void) throws -> [String] {
    let statements = NSMutableArray()
    let unmanaged = Unmanaged.passUnretained(statements)
    sqlite3_trace_v2(
      db, UInt32(SQLITE_TRACE_STMT),
      { _, context, _, extra in
        guard let context, let extra else { return 0 }
        let sql = String(cString: extra.assumingMemoryBound(to: CChar.self))
        Unmanaged<NSMutableArray>.fromOpaque(context).takeUnretainedValue().add(sql)
        return 0
      },
      unmanaged.toOpaque())
    defer { sqlite3_trace_v2(db, 0, nil, nil) }
    try body()
    return statements.compactMap { $0 as? String }
  }

  private func scalarInt(_ db: OpaquePointer, _ sql: String) -> Int {
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return -1 }
    defer { sqlite3_finalize(stmt) }
    guard sqlite3_step(stmt) == SQLITE_ROW else { return -1 }
    return Int(sqlite3_column_int64(stmt, 0))
  }

  private func scalarText(_ db: OpaquePointer, _ sql: String) -> String {
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return "" }
    defer { sqlite3_finalize(stmt) }
    guard sqlite3_step(stmt) == SQLITE_ROW else { return "" }
    return sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
  }

  private func isNull(_ db: OpaquePointer, _ sql: String) -> Bool {
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
    defer { sqlite3_finalize(stmt) }
    guard sqlite3_step(stmt) == SQLITE_ROW else { return false }
    return sqlite3_column_type(stmt, 0) == SQLITE_NULL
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
}
