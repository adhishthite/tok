// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation
import SQLite3

public final class HistoryStore {
  let queue = DispatchQueue(label: "com.adhishthite.tok.history", qos: .utility)
  private let connection: SQLiteConnection
  var db: OpaquePointer? { connection.handle }
  // Latched only by open and schema failures, and only after a second attempt.
  var failed = false
  private var (openFailures, reportedError) = (0, false)
  /// Called on `queue` with a short human message when a row is finally lost, and with nil
  /// after the next successful write. Set it before the first record().
  var onError: ((String?) -> Void)?
  private static let busyMessage =
    "History could not be saved. The database is busy or unavailable."
  let sessionId = UUID().uuidString
  let isoFormatter = ISO8601DateFormatter()
  private var recentTurns: [(token: UUID, rowID: Int64, prices: HotSettings?)] = []
  /// Usage whose row does not exist yet, oldest first. On `queue`.
  private var pendingUsage: [(token: UUID, usage: TurnUsage)] = []
  private static let recentTurnLimit = 64
  // Process-constant config values stamped on every row so measurements can be sliced by config.
  let (endpointAligned, chunkMs, silenceFlushMs): (Bool, Int, Int)
  let (buildId, keepMicWarm, micIdleTimeoutSec): (String?, Bool, Int)
  let (preRollMs, postRollMs, postRollMaxMs): (Int, Int, Int)
  let trailSilenceDb: Double
  var path: String { connection.path }
  static func resolvedPath(_ config: EngineConfiguration) -> String {
    expand(config.historyDbPath)
  }
  fileprivate static func expand(_ path: String) -> String {
    NSString(string: path.isEmpty ? "~/Library/Application Support/Tok/history.db" : path)
      .expandingTildeInPath
  }
  public convenience init(config: EngineConfiguration) {
    self.init(config: config, busyTimeoutMs: SQLiteConnection.defaultBusyTimeoutMs)
  }
  init(config: EngineConfiguration, busyTimeoutMs: Int32) {
    self.connection = SQLiteConnection(
      path: Self.resolvedPath(config), busyTimeoutMs: busyTimeoutMs)
    (endpointAligned, chunkMs, silenceFlushMs) = (
      config.wsEndpointAligned, config.chunkMs, config.silenceFlushMs
    )
    buildId = config.buildId.isEmpty ? nil : config.buildId
    (keepMicWarm, micIdleTimeoutSec) = (config.keepMicrophoneWarm, config.micIdleTimeoutSec)
    (preRollMs, postRollMs, postRollMaxMs) = (
      config.preRollMs, config.postRollMs, config.postRollMaxMs
    )
    trailSilenceDb = config.trailSilenceDb
  }
  private func validateIdentity() -> Bool {
    let result = connection.validateIdentity()
    if result.invalidated { recentTurns.removeAll() }
    if !result.ok { Log.warn("HISTORY", "Could not detach the stale history journal.") }
    return result.ok
  }
  private func openIfNeeded() {
    guard validateIdentity(), connection.handle == nil, !failed else { return }
    do {
      _ = try connection.open(
        create: true, readOnlyAllowed: false, fullMutex: false, chmodExisting: true,
        migrate: HistorySchema.migrate)
    } catch {
      openFailures += 1
      failed = openFailures > 1
      Log.warn("HISTORY", "Failed to open history DB at \(path): \(error)")
    }
  }
  private func report(success: Bool) {
    guard reportedError == success else { return }
    reportedError = !success
    onError?(success ? nil : Self.busyMessage)
  }
  private func write(_ db: OpaquePointer, _ sql: String, _ values: [SQLiteValue]) -> Bool {
    let ok = SQLiteConnection.withRetry { connection.run(db, sql, values) }
    if !ok { Log.warn("HISTORY", "History write failed: \(SQLiteConnection.lastError(db))") }
    return ok
  }
  /// `token` is the turn's identity, which lets updateTurnUsage find the row later. Usage that
  /// arrived before the row is written with it, in the same insert. `prices` are the turn's own,
  /// so a later price change does not reprice its trailing usage.
  public func record(_ entry: TurnRecord, token: UUID? = nil, prices: HotSettings? = nil) {
    queue.async { [weak self] in
      guard let self else { return }
      var entry = entry
      if let token, let index = self.pendingUsage.firstIndex(where: { $0.token == token }) {
        let usage = self.pendingUsage.remove(at: index).usage
        if entry.isLiveRoute == true { usage.priced(using: prices).apply(to: &entry) }
      }
      self.openIfNeeded()
      guard let db = self.db else {
        self.report(success: false)
        return
      }
      let now = Date()
      let values = Self.transcriptionBindings.map { $0.value(self, entry, now) }
      let ok = self.write(db, Self.insertTranscriptionSQL, values)
      if ok, let token {
        self.recentTurns.removeAll { $0.token == token }
        self.recentTurns.append((token, sqlite3_last_insert_rowid(db), prices))
        if self.recentTurns.count > Self.recentTurnLimit { self.recentTurns.removeFirst() }
      }
      self.report(success: ok)
    }
  }
  /// Adds usage the service reported after the turn settled. It can arrive before the row,
  /// because cleanup delays record(), so an unknown token waits for its record().
  func updateTurnUsage(token: UUID, usage: TurnUsage) {
    queue.async { [weak self] in
      guard let self else { return }
      _ = self.validateIdentity()
      guard let index = self.recentTurns.firstIndex(where: { $0.token == token }) else {
        self.pendingUsage.removeAll { $0.token == token }
        self.pendingUsage.append((token, usage))
        if self.pendingUsage.count > Self.recentTurnLimit { self.pendingUsage.removeFirst() }
        return
      }
      guard let db = self.db else { return }
      let turn = self.recentTurns.remove(at: index)
      self.recentTurns.append(turn)
      let usage = usage.priced(using: turn.prices)
      self.report(
        success: self.write(
          db, Self.updateUsageSQL,
          [
            .int(usage.inputTokens), .int(usage.outputTokens), .bool(usage.isMetered),
            .double(usage.transcriptionCostUSD), .int64(turn.rowID),
          ]))
    }
  }
  // The SQL form of TurnUsage.apply(to:): the cleanup cost is the row's own, and a cleanup
  // that ran without a known cost keeps the total unknown.
  private static let updateUsageSQL = """
    UPDATE transcriptions
    SET input_tokens=?1, output_tokens=?2, tokens_metered=?3,
      transcription_cost_usd=COALESCE(?4, transcription_cost_usd),
      cost_usd=CASE
        WHEN ?4 IS NULL THEN cost_usd
        WHEN post_process_status IS NULL THEN ?4
        ELSE ?4 + post_process_cost_usd END
    WHERE id=?5 AND is_live_route=1
    """
  struct TranscriptionBinding {
    let column: String
    let value: (HistoryStore, TurnRecord, Date) -> SQLiteValue
  }
  static let transcriptionBindings = HistorySchema.fields.map {
    TranscriptionBinding(column: $0.0, value: $0.2)
  }
  private static let insertTranscriptionSQL: String = {
    let names = transcriptionBindings.map(\.column).joined(separator: ",")
    let args = transcriptionBindings.map { _ in "?" }.joined(separator: ",")
    return "INSERT INTO transcriptions (\(names)) VALUES (\(args))"
  }()
  func recordCorrection(wrong: String, right: String, appName: String) {
    let sql = """
      INSERT INTO corrections (ts_utc,ts_epoch,session_id,wrong_text,right_text,app_name,build_id)
      VALUES (?,?,?,?,?,?,?)
      """
    enqueue(sql) { store, now in
      [
        .text(store.isoFormatter.string(from: now)), .double(now.timeIntervalSince1970),
        .text(store.sessionId), .text(wrong), .text(right), .text(appName.isEmpty ? nil : appName),
        .text(store.buildId),
      ]
    }
  }
  func recordConnectionEvent(kind: String, turnOpen: Bool, socketAgeS: Double?) {
    let sql =
      "INSERT INTO connection_events (ts_epoch,kind,turn_open,socket_age_s,build_id) VALUES (?,?,?,?,?)"
    enqueue(sql) { store, now in
      [
        .double(now.timeIntervalSince1970), .text(kind), .bool(turnOpen), .double(socketAgeS),
        .text(store.buildId),
      ]
    }
  }
  private func enqueue(_ sql: String, values: @escaping (HistoryStore, Date) -> [SQLiteValue]) {
    queue.async { [weak self] in
      guard let self else { return }
      self.openIfNeeded()
      if let db = self.db { _ = self.write(db, sql, values(self, Date())) }
    }
  }
  public func close() {
    queue.sync {
      guard self.validateIdentity(), self.db != nil else { return }
      self.connection.close(checkpoint: SQLITE_CHECKPOINT_PASSIVE)
      self.recentTurns.removeAll()
      self.pendingUsage.removeAll()
    }
  }
}

// The path is immutable and the connection is confined to the serial queue.
public final class HistoryRepository: @unchecked Sendable {
  private let connection: SQLiteConnection
  private let queue = DispatchQueue(label: "com.adhishthite.tok.history-query", qos: .userInitiated)
  private var checkpointRetryScheduled = false
  var needsSecureCheckpoint: Bool { queue.sync { connection.needsSecureCheckpoint } }
  public static let maxRows = 10_000
  public init(path: String) {
    connection = SQLiteConnection(path: HistoryStore.expand(path))
  }
  private static let filter = """
    FROM transcriptions WHERE ts_epoch >= ?1 AND
    (COALESCE(text,'') LIKE ?2 ESCAPE char(92) OR COALESCE(app_name,'') LIKE ?2 ESCAPE char(92))
    """
  private func filterValues(_ search: String, _ since: Date?) -> [SQLiteValue] {
    let term = search.replacingOccurrences(of: "\\", with: "\\\\")
      .replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
    return [.double(since?.timeIntervalSince1970 ?? 0), .text("%\(term)%")]
  }
  public func entries(search: String = "", since: Date? = nil, limit: Int = 500) async throws
    -> [HistoryEntry]
  {
    let sql = """
      SELECT id,ts_epoch,COALESCE(text,''),outcome,COALESCE(app_name,''),
        CASE WHEN is_live_route=1 THEN 'Live' WHEN is_live_route=0 THEN 'Fallback' ELSE COALESCE(transport,'') END,
        COALESCE(model,''),word_count,cost_usd,input_tokens,output_tokens,COALESCE(tokens_metered,0),
        audio_seconds,event_queue_ms,capture_finalize_ms,first_token_ms,roundtrip_ms,inject_ms,total_ms,ready_ms,
        COALESCE(delivery_outcome,''),COALESCE(finish_mode,''),COALESCE(error,''),
        post_process_status,post_process_model,post_process_ms,post_process_input_tokens,
        post_process_output_tokens,post_process_thinking_tokens,post_process_cost_usd,
        post_process_error,post_process_app_context,COALESCE(transcription_cost_usd,cost_usd),
        capture_start_ms,first_interim_ms
      \(Self.filter) ORDER BY ts_epoch DESC,id DESC LIMIT ?
      """
    let args = filterValues(search, since) + [.int(limit <= 0 ? -1 : min(limit, Self.maxRows))]
    return try await access([]) { db in try self.connection.rows(db, sql, args, Self.entry) }
  }
  private static func entry(_ s: OpaquePointer) -> HistoryEntry {
    func text(_ i: Int32) -> String { SQLiteConnection.text(s, i) }
    func number(_ i: Int32) -> Double? { SQLiteConnection.double(s, i) }
    func int(_ i: Int32) -> Int? { SQLiteConnection.int(s, i) }
    let cleanup = SQLiteConnection.optionalText(s, 23).map {
      PostProcessingMetrics(
        status: $0, model: SQLiteConnection.optionalText(s, 24),
        latencyMs: number(25), inputTokens: int(26), outputTokens: int(27), thinkingTokens: int(28),
        costUSD: number(29), errorCode: SQLiteConnection.optionalText(s, 30),
        appContextUsed: sqlite3_column_int(s, 31) == 1)
    }
    return HistoryEntry(
      id: sqlite3_column_int64(s, 0),
      date: Date(timeIntervalSince1970: sqlite3_column_double(s, 1)),
      text: text(2), outcome: text(3), app: text(4), route: text(5), model: text(6),
      words: Int(sqlite3_column_int(s, 7)), cost: number(8), inputTokens: int(9),
      outputTokens: int(10),
      metered: sqlite3_column_int(s, 11) == 1, audioSeconds: number(12), eventQueueMs: number(13),
      captureMs: number(14), firstTokenMs: number(15), apiMs: number(16), injectionMs: number(17),
      totalMs: number(18), readyMs: number(19), delivery: text(20), finishMode: text(21),
      error: text(22),
      postProcessing: cleanup, transcriptionCost: number(32), captureStartMs: number(33),
      firstInterimMs: number(34))
  }
  public func count(search: String = "", since: Date? = nil) async throws -> Int {
    let args = filterValues(search, since)
    return try await access(0) { db in
      let sql = "SELECT COUNT(*) \(Self.filter)"
      return try self.connection.rows(db, sql, args) { Int(sqlite3_column_int64($0, 0)) }.first ?? 0
    }
  }
  public func statistics(since: Date) async throws -> HistoryStatistics {
    let sql = """
      SELECT word_count,COALESCE(cost_usd,transcription_cost_usd),total_ms,
        post_process_status,post_process_cost_usd,tokens_metered
      FROM transcriptions WHERE outcome='success' AND ts_epoch >= ?
      """
    return try await access(.empty) { db in
      var (count, words, unpriced, metered) = (0, 0, 0, 0)
      var cost = 0.0
      var latencies: [Double] = []
      try self.connection.each(db, sql, [.double(since.timeIntervalSince1970)]) { stmt in
        count += 1
        words += Int(sqlite3_column_int(stmt, 0))
        cost += SQLiteConnection.double(stmt, 1) ?? 0
        if !["", "off", "skipped"].contains(SQLiteConnection.text(stmt, 3)),
          SQLiteConnection.double(stmt, 4) == nil
        {
          unpriced += 1
        }
        if sqlite3_column_int(stmt, 5) == 1 { metered += 1 }
        if let value = SQLiteConnection.double(stmt, 2), value.isFinite { latencies.append(value) }
      }
      latencies.sort()
      return HistoryStatistics(
        count: count, words: words, cost: cost,
        medianMs: SQLiteConnection.percentile(latencies, 0.5),
        p95Ms: SQLiteConnection.percentile(latencies, 0.95),
        unpricedCleanupCount: unpriced, meteredCount: metered, unmeteredCount: count - metered)
    }
  }
  public func delete(ids: Set<Int64>) async throws {
    guard !ids.isEmpty else { return }
    try await mutate { db in
      for id in ids {
        try self.connection.execute(db, "DELETE FROM transcriptions WHERE id=?", [.int64(id)])
      }
    }
  }
  public func prune(before cutoff: Date) async throws {
    try await mutate { db in
      for table in ["transcriptions", "corrections", "connection_events"]
      where HistorySchema.tableExists(table, in: db) {
        try self.connection.execute(
          db, "DELETE FROM \(table) WHERE ts_epoch < ?", [.double(cutoff.timeIntervalSince1970)])
      }
    }
  }
  public func clear() async throws {
    try await mutate { db in
      try SQLiteConnection.exec(db, "DELETE FROM transcriptions; DELETE FROM corrections;")
      if HistorySchema.tableExists("connection_events", in: db) {
        try SQLiteConnection.exec(db, "DELETE FROM connection_events")
      }
    }
  }
  private func mutate(_ body: @escaping (OpaquePointer) throws -> Void) async throws {
    try await access((), write: true) { db in
      do {
        let checkpointed = try SQLiteConnection.transaction(db, secure: true) { try body(db) }
        self.connection.captureSidecars()
        self.connection.noteSecureCheckpointResult(checkpointed)
        if !checkpointed {
          self.scheduleSecureCheckpointRetry()
        }
      } catch {
        if SQLiteConnection.isReadOnlyError(db) {
          self.connection.clearSidecarsIfUnchanged()
          self.connection.close(checkpoint: nil)
        }
        throw HistoryRepositoryError.queryFailed
      }
    }
  }
  private func scheduleSecureCheckpointRetry(remaining: Int = 15) {
    guard !checkpointRetryScheduled, remaining > 0 else { return }
    checkpointRetryScheduled = true
    queue.asyncAfter(deadline: .now() + 0.2) { [weak self] in
      guard let self else { return }
      self.checkpointRetryScheduled = false
      guard self.connection.needsSecureCheckpoint else { return }
      if !self.connection.retryPendingSecureCheckpoint(nonBlocking: true) {
        self.scheduleSecureCheckpointRetry(remaining: remaining - 1)
      }
    }
  }
  private func access<T: Sendable>(
    _ empty: T, write: Bool = false,
    _ body: @escaping (OpaquePointer) throws -> T
  ) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
      queue.async {
        continuation.resume(
          with: Result {
            do {
              let db = try self.connection.open(
                create: false, readOnlyAllowed: !write, migrate: HistorySchema.migrate)
              if self.connection.needsSecureCheckpoint {
                _ = self.connection.retryPendingSecureCheckpoint(nonBlocking: true)
              }
              return try db.map(body) ?? empty
            } catch SQLiteOpenError.migrationFailed(let error) {
              throw error
            } catch is SQLiteOpenError { throw HistoryRepositoryError.databaseUnavailable }
          })
      }
    }
  }
}
