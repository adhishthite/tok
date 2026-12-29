// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation
import SQLite3
import XCTest

@testable import TokEngine

/// Audit F29. A single busy database used to latch HistoryStore.failed for the lifetime of
/// the engine, silently, so every later dictation went unrecorded.
final class HistoryStoreResilienceTests: XCTestCase {
  func testBusyDatabaseRetriesThenReportsAndRecovers() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    var config = EngineConfiguration()
    config.historyDbPath = directory.appendingPathComponent("history.db").path
    let store = HistoryStore(config: config, busyTimeoutMs: 750)
    defer { store.close() }

    let reportLock = NSLock()
    var messages: [String?] = []
    let failure = expectation(description: "Lost row reported")
    let recovery = expectation(description: "Recovery reported")
    store.onError = { message in
      reportLock.lock()
      messages.append(message)
      reportLock.unlock()
      if message == nil { recovery.fulfill() } else { failure.fulfill() }
    }

    store.record(Self.turn("first"))
    store.queue.sync {}
    XCTAssertEqual(rowCount(config.historyDbPath), 1)

    // A lock shorter than the connection's busy timeout: the row must still land and
    // nothing is reported.
    let transient = try WriteLock(path: config.historyDbPath)
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { transient.release() }
    store.record(Self.turn("transient"))
    store.queue.sync {}
    XCTAssertEqual(rowCount(config.historyDbPath), 2)
    reportLock.lock()
    XCTAssertTrue(messages.isEmpty, "a lock that clears in time is not a user-visible error")
    reportLock.unlock()

    // A lock held past the busy timeout and both retries: this row is lost, and only this
    // row.
    let sustained = try WriteLock(path: config.historyDbPath)
    store.record(Self.turn("lost"))
    wait(for: [failure], timeout: 30)
    reportLock.lock()
    XCTAssertEqual(messages.count, 1)
    XCTAssertEqual(
      messages.first ?? nil, "History could not be saved. The database is busy or unavailable.")
    reportLock.unlock()

    sustained.release()
    store.record(Self.turn("after"))
    wait(for: [recovery], timeout: 30)
    store.queue.sync {}
    XCTAssertEqual(rowCount(config.historyDbPath), 3, "history keeps working after a lost row")
  }

  func testOpenFailureDoesNotLatchOnTheFirstAttempt() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    // A plain file where the history directory belongs: creating the directory fails.
    let blocker = directory.appendingPathComponent("blocked")
    try Data().write(to: blocker)
    var config = EngineConfiguration()
    config.historyDbPath = blocker.appendingPathComponent("history.db").path
    let store = HistoryStore(config: config)
    defer { store.close() }
    let failure = expectation(description: "Open failure reported")
    let recovery = expectation(description: "Recovery reported")
    store.onError = { if $0 == nil { recovery.fulfill() } else { failure.fulfill() } }

    store.record(Self.turn("before"))
    wait(for: [failure], timeout: 5)
    store.queue.sync { XCTAssertFalse(store.failed, "one bad open must not latch") }

    try FileManager.default.removeItem(at: blocker)
    store.record(Self.turn("after"))
    wait(for: [recovery], timeout: 5)
    store.queue.sync {}
    XCTAssertEqual(rowCount(config.historyDbPath), 1)
  }

  func testLateUsageUpdatesMatchingRowAndTracksLRU() throws {
    let store = try makeStore()
    let retained = UUID()
    let evicted = UUID()
    store.record(Self.turn("retained"), token: retained)
    store.record(Self.turn("evicted"), token: evicted)
    for _ in 0..<62 { store.record(Self.turn("other"), token: UUID()) }
    store.updateTurnUsage(token: retained, usage: Self.usage(1, nil))
    XCTAssertEqual(
      try store.fixtureUsage(text: "retained"),
      [StoredUsage(input: 1, metered: false, totalCost: 0)],
      "one count is neither metered nor priced")
    store.record(Self.turn("new"), token: UUID())
    store.updateTurnUsage(token: retained, usage: Self.usage(12, 4, cost: 0.125))
    store.updateTurnUsage(token: evicted, usage: Self.usage(99, 99, cost: 1))
    XCTAssertEqual(
      try store.fixtureUsage(text: "retained"),
      [StoredUsage(input: 12, output: 4, metered: true, transcriptionCost: 0.125, totalCost: 0.125)]
    )
    XCTAssertEqual(
      try store.fixtureUsage(text: "evicted"), [StoredUsage(metered: false, totalCost: 0)])
    try store.queue.sync {
      let db = try XCTUnwrap(store.db)
      var stmt: OpaquePointer?
      defer { sqlite3_finalize(stmt) }
      XCTAssertEqual(sqlite3_prepare_v2(db, "PRAGMA busy_timeout;", -1, &stmt, nil), SQLITE_OK)
      XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
      XCTAssertEqual(sqlite3_column_int(stmt, 0), 2000)
    }
  }

  func testUsageKeepsTheCleanupCostInBothArrivalOrders() throws {
    let store = try makeStore()
    let cases: [(cleanup: PostProcessingMetrics, total: Double?)] = [
      (PostProcessingMetrics(status: "completed", costUSD: 0.25), 0.375),
      (.off, 0.125),
      // A cleanup with no known cost keeps the total unknown instead of understating it.
      (PostProcessingMetrics(status: "timed_out"), nil),
    ]
    for (index, item) in cases.enumerated() {
      var turn = Self.turn("turn \(index)")
      turn.postProcessing = item.cleanup
      turn.transcriptionCostUSD = 0.5
      turn.costUSD = item.cleanup.costUSD.map { 0.5 + $0 }
      let usage = Self.usage(12, 4, cost: 0.125)
      let after = UUID()
      store.record(turn, token: after)
      store.updateTurnUsage(token: after, usage: usage)
      let before = UUID()
      store.updateTurnUsage(token: before, usage: usage)
      store.record(turn, token: before)
      let expected = StoredUsage(
        input: 12, output: 4, metered: true, transcriptionCost: 0.125,
        cleanupCost: item.cleanup.costUSD, totalCost: item.total)
      XCTAssertEqual(try store.fixtureUsage(text: "turn \(index)"), [expected, expected])
    }
  }

  func testAMissingCountKeepsTheEstimatedCostInBothArrivalOrders() throws {
    let store = try makeStore()
    var turn = Self.turn("partial")
    turn.transcriptionCostUSD = 0.5
    turn.costUSD = 0.5
    let after = UUID()
    store.record(turn, token: after)
    store.updateTurnUsage(token: after, usage: Self.usage(40, nil))
    let before = UUID()
    store.updateTurnUsage(token: before, usage: Self.usage(40, nil))
    store.record(turn, token: before)
    let expected = StoredUsage(input: 40, metered: false, transcriptionCost: 0.5, totalCost: 0.5)
    XCTAssertEqual(try store.fixtureUsage(text: "partial"), [expected, expected])
  }

  func testUsageNeverReachesARowTheLiveRouteDidNotSettle() throws {
    let store = try makeStore()
    for route in [false, nil] as [Bool?] {
      let text = "route \(String(describing: route))"
      var turn = Self.turn(text)
      turn.isLiveRoute = route
      turn.inputTokens = 7
      turn.outputTokens = 3
      turn.tokensMetered = true
      turn.transcriptionCostUSD = 0.5
      turn.costUSD = 0.5
      let after = UUID()
      store.record(turn, token: after)
      store.updateTurnUsage(token: after, usage: Self.usage(12, 4, cost: 0.125))
      let before = UUID()
      store.updateTurnUsage(token: before, usage: Self.usage(12, 4, cost: 0.125))
      store.record(turn, token: before)
      let untouched = StoredUsage(
        input: 7, output: 3, metered: true, transcriptionCost: 0.5, totalCost: 0.5)
      XCTAssertEqual(try store.fixtureUsage(text: text), [untouched, untouched])
    }
  }

  func testEarlyUsageIsBoundedAndTheLatestReportWins() throws {
    let store = try makeStore()
    let dropped = UUID()
    let kept = UUID()
    store.updateTurnUsage(token: dropped, usage: Self.usage(1, 1, cost: 1))
    store.updateTurnUsage(token: kept, usage: Self.usage(2, 2, cost: 2))
    for _ in 0..<62 { store.updateTurnUsage(token: UUID(), usage: Self.usage(3, 3, cost: 3)) }
    store.updateTurnUsage(token: kept, usage: Self.usage(12, 4, cost: 0.125))
    store.updateTurnUsage(token: UUID(), usage: Self.usage(3, 3, cost: 3))
    store.record(Self.turn("dropped"), token: dropped)
    store.record(Self.turn("kept"), token: kept)
    XCTAssertEqual(
      try store.fixtureUsage(text: "dropped"), [StoredUsage(metered: false, totalCost: 0)])
    XCTAssertEqual(
      try store.fixtureUsage(text: "kept"),
      [StoredUsage(input: 12, output: 4, metered: true, transcriptionCost: 0.125, totalCost: 0.125)]
    )
  }

  private func makeStore() throws -> HistoryStore {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var config = EngineConfiguration()
    config.historyDbPath = directory.appendingPathComponent("history.db").path
    let store = HistoryStore(config: config)
    addTeardownBlock {
      store.close()
      try? FileManager.default.removeItem(at: directory)
    }
    return store
  }

  private static func usage(_ input: Int?, _ output: Int?, cost: Double? = nil) -> TurnUsage {
    TurnUsage(inputTokens: input, outputTokens: output, transcriptionCostUSD: cost)
  }

  // Holds the database's single write slot from a second connection, the way another
  // process browsing history would.
  private final class WriteLock {
    private var db: OpaquePointer?
    init(path: String) throws {
      var handle: OpaquePointer?
      guard sqlite3_open(path, &handle) == SQLITE_OK, let opened = handle else {
        throw CocoaError(.fileReadUnknown)
      }
      db = opened
      guard sqlite3_exec(opened, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else {
        throw CocoaError(.fileWriteNoPermission)
      }
    }
    func release() {
      guard let db = db else { return }
      sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
      sqlite3_close(db)
      self.db = nil
    }
  }

  private func rowCount(_ path: String) -> Int {
    var db: OpaquePointer?
    guard sqlite3_open(path, &db) == SQLITE_OK else { return -1 }
    defer { sqlite3_close(db) }
    var statement: OpaquePointer?
    guard
      sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM transcriptions", -1, &statement, nil)
        == SQLITE_OK
    else { return -1 }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW else { return -1 }
    return Int(sqlite3_column_int(statement, 0))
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
