// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation
import SQLite3

public enum HistoryRepositoryError: LocalizedError {
  case databaseUnavailable
  case queryFailed
  public var errorDescription: String? {
    switch self {
    case .databaseUnavailable: "Could not open history. Check that the database is readable."
    case .queryFailed: "Could not update history. Try again after the current dictation."
    }
  }
}

public struct HistoryEntry: Identifiable, Sendable {
  public let (id, date, text): (Int64, Date, String)
  public let (outcome, app, route): (String, String, String)
  public let (model, words, cost): (String, Int, Double?)
  public let (inputTokens, outputTokens, metered): (Int?, Int?, Bool)
  public let (audioSeconds, eventQueueMs, captureMs): (Double?, Double?, Double?)
  public let (firstTokenMs, apiMs, injectionMs): (Double?, Double?, Double?)
  public let (totalMs, readyMs, delivery): (Double?, Double?, String)
  public let (finishMode, error): (String, String)
  public var (postProcessing, transcriptionCost): (PostProcessingMetrics?, Double?)
  public var (captureStartMs, firstInterimMs): (Double?, Double?)
  public var preview: String { String(text.prefix(200)).replacingOccurrences(of: "\n", with: " ") }
}

public struct HistoryStatistics: Sendable {
  public let (count, words, cost): (Int, Int, Double)
  public let (medianMs, p95Ms): (Double?, Double?)
  public var unpricedCleanupCount: Int = 0
  public var meteredCount: Int = 0
  public var unmeteredCount: Int = 0
  public static let empty = HistoryStatistics(
    count: 0, words: 0, cost: 0, medianMs: nil, p95Ms: nil)
}

public struct TurnRecord: Sendable {
  public var (outcome, text, charCount): (String, String?, Int)
  public var (wordCount, transport, model): (Int, String?, String?)
  public var (isLiveRoute, fallbackReason, audioSeconds): (Bool?, String?, Double?)
  public var (firstTokenMs, roundtripMs, captureFinalizeMs): (Double?, Double?, Double?)
  public var (injectMs, totalMs, injected): (Double?, Double?, Bool?)
  public var (inputTokens, outputTokens, tokensMetered): (Int?, Int?, Bool?)
  public var (costUSD, languageCodes, smartMode): (Double?, String, Bool)
  public var (vadMode, error, appBundleId): (String, String?, String?)
  public var (appName, inputDevice, inputTransport): (String?, String?, String?)
  public var (peakDb, speechFrames, settlePath): (Double?, Int?, String?)
  public var (finishMode, eventQueueMs, readyMs): (String?, Double?, Double?)
  public var (deliveryOutcome, postProcessing): (String?, PostProcessingMetrics?)
  public var (transcriptionCostUSD, captureStartMs, firstInterimMs): (Double?, Double?, Double?)
  public var (keyDownEpoch, keyUpEpoch, experimentTag): (Double?, Double?, String?)
  public var (micStateAtKeydown, msSincePrevCapture, prerollMsUsed): (String?, Double?, Double?)
  public var (startingNoticeShown, onsetDb, finalizeExit): (Bool?, Double?, String?)
  public var (finalizeDrainMs, trailWaitMs, bankedQuietMs): (Double?, Double?, Double?)
  public var (quietResets, trailPeakDb, noiseFloorDb): (Int?, Double?, Double?)
  public var (quietThresholdDb, socketStateAtKeydown, socketAgeMs): (Double?, String?, Double?)
  public var (reconnectedDuringTurn, hedgeFired, hedgeWinner): (Bool?, Bool?, String?)
  public var (commitToLastSendMs, commitToFirstMsgMs, commitToFinalMs): (Double?, Double?, Double?)
  public var commitToTurnCompleteMs: Double?

  public init(
    outcome: String, text: String? = nil, charCount: Int = 0, wordCount: Int = 0,
    transport: String? = nil, model: String? = nil, isLiveRoute: Bool? = nil,
    fallbackReason: String? = nil, audioSeconds: Double? = nil, firstTokenMs: Double? = nil,
    roundtripMs: Double? = nil, captureFinalizeMs: Double? = nil, injectMs: Double? = nil,
    totalMs: Double? = nil, injected: Bool? = nil, inputTokens: Int? = nil,
    outputTokens: Int? = nil, tokensMetered: Bool? = nil, costUSD: Double? = nil,
    languageCodes: String = "", smartMode: Bool = false, vadMode: String = "",
    error: String? = nil, appBundleId: String? = nil, appName: String? = nil,
    inputDevice: String? = nil, inputTransport: String? = nil, peakDb: Double? = nil,
    speechFrames: Int? = nil, settlePath: String? = nil, finishMode: String? = nil,
    eventQueueMs: Double? = nil, readyMs: Double? = nil, deliveryOutcome: String? = nil,
    postProcessing: PostProcessingMetrics? = nil, transcriptionCostUSD: Double? = nil,
    captureStartMs: Double? = nil, firstInterimMs: Double? = nil, keyDownEpoch: Double? = nil,
    keyUpEpoch: Double? = nil, experimentTag: String? = nil, micStateAtKeydown: String? = nil,
    msSincePrevCapture: Double? = nil, prerollMsUsed: Double? = nil,
    startingNoticeShown: Bool? = nil, onsetDb: Double? = nil, finalizeExit: String? = nil,
    finalizeDrainMs: Double? = nil, trailWaitMs: Double? = nil, bankedQuietMs: Double? = nil,
    quietResets: Int? = nil, trailPeakDb: Double? = nil, noiseFloorDb: Double? = nil,
    quietThresholdDb: Double? = nil, socketStateAtKeydown: String? = nil,
    socketAgeMs: Double? = nil, reconnectedDuringTurn: Bool? = nil, hedgeFired: Bool? = nil,
    hedgeWinner: String? = nil, commitToLastSendMs: Double? = nil,
    commitToFirstMsgMs: Double? = nil, commitToFinalMs: Double? = nil,
    commitToTurnCompleteMs: Double? = nil
  ) {
    (self.outcome, self.text, self.charCount) = (outcome, text, charCount)
    (self.wordCount, self.transport, self.model) = (wordCount, transport, model)
    (self.isLiveRoute, self.fallbackReason) = (isLiveRoute, fallbackReason)
    (self.audioSeconds, self.firstTokenMs) = (audioSeconds, firstTokenMs)
    (self.roundtripMs, self.captureFinalizeMs) = (roundtripMs, captureFinalizeMs)
    (self.injectMs, self.totalMs, self.injected) = (injectMs, totalMs, injected)
    (self.inputTokens, self.outputTokens) = (inputTokens, outputTokens)
    (self.tokensMetered, self.costUSD, self.languageCodes) = (tokensMetered, costUSD, languageCodes)
    (self.smartMode, self.vadMode, self.error) = (smartMode, vadMode, error)
    (self.appBundleId, self.appName, self.inputDevice) = (appBundleId, appName, inputDevice)
    (self.inputTransport, self.peakDb, self.speechFrames) = (inputTransport, peakDb, speechFrames)
    (self.settlePath, self.finishMode, self.eventQueueMs) = (settlePath, finishMode, eventQueueMs)
    (self.readyMs, self.deliveryOutcome) = (readyMs, deliveryOutcome)
    (self.postProcessing, self.transcriptionCostUSD) = (postProcessing, transcriptionCostUSD)
    (self.captureStartMs, self.firstInterimMs) = (captureStartMs, firstInterimMs)
    (self.keyDownEpoch, self.keyUpEpoch) = (keyDownEpoch, keyUpEpoch)
    (self.experimentTag, self.micStateAtKeydown) = (experimentTag, micStateAtKeydown)
    (self.msSincePrevCapture, self.prerollMsUsed) = (msSincePrevCapture, prerollMsUsed)
    (self.startingNoticeShown, self.onsetDb) = (startingNoticeShown, onsetDb)
    (self.finalizeExit, self.finalizeDrainMs) = (finalizeExit, finalizeDrainMs)
    (self.trailWaitMs, self.bankedQuietMs) = (trailWaitMs, bankedQuietMs)
    (self.quietResets, self.trailPeakDb) = (quietResets, trailPeakDb)
    (self.noiseFloorDb, self.quietThresholdDb) = (noiseFloorDb, quietThresholdDb)
    (self.socketStateAtKeydown, self.socketAgeMs) = (socketStateAtKeydown, socketAgeMs)
    (self.reconnectedDuringTurn, self.hedgeFired) = (reconnectedDuringTurn, hedgeFired)
    (self.hedgeWinner, self.commitToLastSendMs) = (hedgeWinner, commitToLastSendMs)
    (self.commitToFirstMsgMs, self.commitToFinalMs) = (commitToFirstMsgMs, commitToFinalMs)
    self.commitToTurnCompleteMs = commitToTurnCompleteMs
  }
}

struct TurnUsage: Sendable {
  let (inputTokens, outputTokens, transcriptionCostUSD): (Int?, Int?, Double?)

  var isMetered: Bool { inputTokens != nil && outputTokens != nil }

  /// The same counts at the prices the turn was recorded with. Incomplete counts are unchanged.
  func priced(using prices: HotSettings?) -> TurnUsage {
    guard let prices, let inputTokens, let outputTokens else { return self }
    return TurnUsage(
      inputTokens: inputTokens, outputTokens: outputTokens,
      transcriptionCostUSD: prices.transcriptionCostUSD(
        inputTokens: inputTokens, outputTokens: outputTokens, isLiveRoute: true))
  }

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

/// Build 15 stored third-party (TypeSafe) judgments in `corrections.genuineness` and
/// `transcriptions.jev_*`. These columns are dropped so no judgment outlives the removed
/// integration. Rows are kept.
public enum HistoryRetiredColumns {
  static let columns: [(table: String, column: String)] = [
    ("corrections", "genuineness"), ("transcriptions", "jev_filler"),
    ("transcriptions", "jev_plausibility"), ("transcriptions", "jev_register"),
    ("transcriptions", "jev_language"), ("transcriptions", "jev_model"),
    ("transcriptions", "jev_ms"), ("transcriptions", "jev_input_tokens"),
  ]

  public static func removeIfPresent(configuration: EngineConfiguration) {
    let path = HistoryStore.resolvedPath(configuration)
    guard FileManager.default.fileExists(atPath: path) else { return }
    var handle: OpaquePointer?
    defer { sqlite3_close(handle) }
    guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db = handle
    else {
      return Log.warn("HISTORY", "Could not open history to remove retired judgment columns.")
    }
    sqlite3_busy_timeout(db, SQLiteConnection.defaultBusyTimeoutMs)
    let removed = remove(from: db)
    // Runs even with nothing to remove, so a checkpoint that was busy last time is finished here.
    if !SQLiteConnection.checkpoint(db) || !removed {
      Log.warn("HISTORY", "Retired judgment cleanup is incomplete; the next launch retries it.")
    }
  }
  private static func present(_ db: OpaquePointer) -> [(table: String, column: String)] {
    var names: [String: Set<String>] = [:]
    for table in Set(columns.map(\.table)) {
      names[table] = try? HistorySchema.columnNames(of: table, in: db)
    }
    return columns.filter { names[$0.table]?.contains($0.column) == true }
  }
  static func hasAny(in db: OpaquePointer) -> Bool { !present(db).isEmpty }
  @discardableResult
  static func remove(from db: OpaquePointer) -> Bool {
    let found = present(db)
    guard !found.isEmpty else { return true }
    sqlite3_exec(db, "PRAGMA secure_delete=ON", nil, nil, nil)
    var success = true
    for (table, column) in found {
      do { try SQLiteConnection.exec(db, "ALTER TABLE \(table) DROP COLUMN \(column)") } catch {
        success = false
        Log.warn("HISTORY", "Could not drop \(table).\(column): \(SQLiteConnection.lastError(db))")
      }
    }
    if HistorySchema.tableExists("corrections", in: db) {
      try? SQLiteConnection.exec(
        db, "UPDATE corrections SET source = 'ax_readback' WHERE source = 'ax_readback_jev'")
    }
    return success && !hasAny(in: db)
  }
}

enum HistorySchema {
  static let currentVersion: Int32 = 1
  typealias Column = (name: String, type: String)
  static let fields: [(String, String, (HistoryStore, TurnRecord, Date) -> SQLiteValue)] = [
    ("ts_utc", "TEXT", { s, _, now in .text(s.isoFormatter.string(from: now)) }),
    ("ts_epoch", "REAL", { _, _, now in .double(now.timeIntervalSince1970) }),
    ("session_id", "TEXT", { s, _, _ in .text(s.sessionId) }),
    ("outcome", "TEXT", { _, r, _ in .text(r.outcome) }),
    ("text", "TEXT", { _, r, _ in .text(r.text) }),
    ("char_count", "INTEGER", { _, r, _ in .int(r.charCount) }),
    ("word_count", "INTEGER", { _, r, _ in .int(r.wordCount) }),
    ("transport", "TEXT", { _, r, _ in .text(r.transport) }),
    ("model", "TEXT", { _, r, _ in .text(r.model) }),
    ("is_live_route", "INTEGER", { _, r, _ in .bool(r.isLiveRoute) }),
    ("fallback_reason", "TEXT", { _, r, _ in .text(r.fallbackReason) }),
    ("audio_seconds", "REAL", { _, r, _ in .double(r.audioSeconds) }),
    ("first_token_ms", "REAL", { _, r, _ in .double(r.firstTokenMs) }),
    ("roundtrip_ms", "REAL", { _, r, _ in .double(r.roundtripMs) }),
    ("capture_finalize_ms", "REAL", { _, r, _ in .double(r.captureFinalizeMs) }),
    ("inject_ms", "REAL", { _, r, _ in .double(r.injectMs) }),
    ("total_ms", "REAL", { _, r, _ in .double(r.totalMs) }),
    ("injected", "INTEGER", { _, r, _ in .bool(r.injected) }),
    ("input_tokens", "INTEGER", { _, r, _ in .int(r.inputTokens) }),
    ("output_tokens", "INTEGER", { _, r, _ in .int(r.outputTokens) }),
    ("tokens_metered", "INTEGER", { _, r, _ in .bool(r.tokensMetered) }),
    ("cost_usd", "REAL", { _, r, _ in .double(r.costUSD) }),
    ("language_codes", "TEXT", { _, r, _ in .text(r.languageCodes) }),
    ("smart_mode", "INTEGER", { _, r, _ in .bool(r.smartMode) }),
    ("vad_mode", "TEXT", { _, r, _ in .text(r.vadMode) }),
    ("error", "TEXT", { _, r, _ in .text(r.error) }),
    ("app_bundle_id", "TEXT", { _, r, _ in .text(r.appBundleId) }),
    ("app_name", "TEXT", { _, r, _ in .text(r.appName) }),
    ("peak_db", "REAL", { _, r, _ in .double(r.peakDb) }),
    ("speech_frames", "INTEGER", { _, r, _ in .int(r.speechFrames) }),
    ("settle_path", "TEXT", { _, r, _ in .text(r.settlePath) }),
    ("endpoint_aligned", "INTEGER", { s, _, _ in .bool(s.endpointAligned) }),
    ("chunk_ms", "INTEGER", { s, _, _ in .int(s.chunkMs) }),
    ("silence_flush_ms", "INTEGER", { s, _, _ in .int(s.silenceFlushMs) }),
    ("build_id", "TEXT", { s, _, _ in .text(s.buildId) }),
    ("input_device", "TEXT", { _, r, _ in .text(r.inputDevice) }),
    ("input_transport", "TEXT", { _, r, _ in .text(r.inputTransport) }),
    ("finish_mode", "TEXT", { _, r, _ in .text(r.finishMode) }),
    ("event_queue_ms", "REAL", { _, r, _ in .double(r.eventQueueMs) }),
    ("ready_ms", "REAL", { _, r, _ in .double(r.readyMs) }),
    ("delivery_outcome", "TEXT", { _, r, _ in .text(r.deliveryOutcome) }),
    ("capture_start_ms", "REAL", { _, r, _ in .double(r.captureStartMs) }),
    ("first_interim_ms", "REAL", { _, r, _ in .double(r.firstInterimMs) }),
    ("key_down_epoch", "REAL", { _, r, _ in .double(r.keyDownEpoch) }),
    ("key_up_epoch", "REAL", { _, r, _ in .double(r.keyUpEpoch) }),
    ("keep_mic_warm", "INTEGER", { s, _, _ in .bool(s.keepMicWarm) }),
    ("mic_idle_timeout_s", "INTEGER", { s, _, _ in .int(s.micIdleTimeoutSec) }),
    ("pre_roll_ms", "INTEGER", { s, _, _ in .int(s.preRollMs) }),
    ("post_roll_ms", "INTEGER", { s, _, _ in .int(s.postRollMs) }),
    ("post_roll_max_ms", "INTEGER", { s, _, _ in .int(s.postRollMaxMs) }),
    ("trail_silence_db", "REAL", { s, _, _ in .double(s.trailSilenceDb) }),
    ("experiment_tag", "TEXT", { _, r, _ in .text(r.experimentTag) }),
    ("mic_state_at_keydown", "TEXT", { _, r, _ in .text(r.micStateAtKeydown) }),
    ("ms_since_prev_capture", "REAL", { _, r, _ in .double(r.msSincePrevCapture) }),
    ("preroll_ms_used", "REAL", { _, r, _ in .double(r.prerollMsUsed) }),
    ("starting_notice_shown", "INTEGER", { _, r, _ in .bool(r.startingNoticeShown) }),
    ("onset_db", "REAL", { _, r, _ in .double(r.onsetDb) }),
    ("finalize_exit", "TEXT", { _, r, _ in .text(r.finalizeExit) }),
    ("finalize_drain_ms", "REAL", { _, r, _ in .double(r.finalizeDrainMs) }),
    ("trail_wait_ms", "REAL", { _, r, _ in .double(r.trailWaitMs) }),
    ("banked_quiet_ms", "REAL", { _, r, _ in .double(r.bankedQuietMs) }),
    ("quiet_resets", "INTEGER", { _, r, _ in .int(r.quietResets) }),
    ("trail_peak_db", "REAL", { _, r, _ in .double(r.trailPeakDb) }),
    ("noise_floor_db", "REAL", { _, r, _ in .double(r.noiseFloorDb) }),
    ("socket_state_at_keydown", "TEXT", { _, r, _ in .text(r.socketStateAtKeydown) }),
    ("socket_age_ms", "REAL", { _, r, _ in .double(r.socketAgeMs) }),
    ("reconnected_during_turn", "INTEGER", { _, r, _ in .bool(r.reconnectedDuringTurn) }),
    ("hedge_fired", "INTEGER", { _, r, _ in .bool(r.hedgeFired) }),
    ("hedge_winner", "TEXT", { _, r, _ in .text(r.hedgeWinner) }),
    ("commit_to_last_send_ms", "REAL", { _, r, _ in .double(r.commitToLastSendMs) }),
    ("commit_to_first_msg_ms", "REAL", { _, r, _ in .double(r.commitToFirstMsgMs) }),
    ("commit_to_final_ms", "REAL", { _, r, _ in .double(r.commitToFinalMs) }),
    ("commit_to_turn_complete_ms", "REAL", { _, r, _ in .double(r.commitToTurnCompleteMs) }),
    ("quiet_threshold_db", "REAL", { _, r, _ in .double(r.quietThresholdDb) }),
    ("post_process_status", "TEXT", { _, r, _ in .text(r.postProcessing?.status) }),
    ("post_process_model", "TEXT", { _, r, _ in .text(r.postProcessing?.model) }),
    ("post_process_ms", "REAL", { _, r, _ in .double(r.postProcessing?.latencyMs) }),
    ("post_process_input_tokens", "INTEGER", { _, r, _ in .int(r.postProcessing?.inputTokens) }),
    ("post_process_output_tokens", "INTEGER", { _, r, _ in .int(r.postProcessing?.outputTokens) }),
    (
      "post_process_thinking_tokens", "INTEGER",
      { _, r, _ in .int(r.postProcessing?.thinkingTokens) }
    ),
    ("post_process_cost_usd", "REAL", { _, r, _ in .double(r.postProcessing?.costUSD) }),
    ("post_process_error", "TEXT", { _, r, _ in .text(r.postProcessing?.errorCode) }),
    ("post_process_app_context", "INTEGER", { _, r, _ in .bool(r.postProcessing?.appContextUsed) }),
    ("transcription_cost_usd", "REAL", { _, r, _ in .double(r.transcriptionCostUSD) }),
  ]
  static let transcriptionColumns: [Column] = [("id", "INTEGER")] + fields.map { ($0.0, $0.1) }
  static let connectionEventColumns: [Column] = [
    ("id", "INTEGER"), ("ts_epoch", "REAL"), ("kind", "TEXT"), ("turn_open", "INTEGER"),
    ("socket_age_s", "REAL"), ("build_id", "TEXT"),
  ]
  static let requiredTranscriptionColumnNames = Set(transcriptionColumns.map(\.name))
  static let requiredConnectionEventColumnNames = Set(connectionEventColumns.map(\.name))
  private static func definition(_ col: Column, fresh: Bool) -> String {
    let base = "\(col.name) \(col.type)"
    switch col.name {
    case "char_count", "word_count": return base + " NOT NULL DEFAULT 0"
    case "id": return base + " PRIMARY KEY AUTOINCREMENT"
    case "ts_utc", "ts_epoch", "session_id", "outcome", "kind":
      return fresh ? base + " NOT NULL" : base
    default: return base
    }
  }
  static func migrate(_ db: OpaquePointer) throws {
    guard try userVersion(of: db) < currentVersion else { return }
    // Dropped judgments must also leave the journal, not only the schema.
    try SQLiteConnection.transaction(db, secure: HistoryRetiredColumns.hasAny(in: db)) {
      guard try userVersion(of: db) < currentVersion else { return }
      for (table, columns) in [
        ("transcriptions", transcriptionColumns), ("connection_events", connectionEventColumns),
      ] {
        let defs = columns.map { definition($0, fresh: true) }.joined(separator: ", ")
        try SQLiteConnection.exec(db, "CREATE TABLE IF NOT EXISTS \(table) (\(defs))")
        let existing = try columnNames(of: table, in: db)
        for col in columns.dropFirst() where !existing.contains(col.name) {
          try SQLiteConnection.exec(
            db, "ALTER TABLE \(table) ADD COLUMN \(definition(col, fresh: false))")
        }
      }
      try SQLiteConnection.exec(
        db,
        """
        CREATE TABLE IF NOT EXISTS corrections (
          id INTEGER PRIMARY KEY AUTOINCREMENT, ts_utc TEXT NOT NULL, ts_epoch REAL NOT NULL,
          session_id TEXT NOT NULL, wrong_text TEXT NOT NULL, right_text TEXT NOT NULL,
          app_name TEXT, source TEXT NOT NULL DEFAULT 'ax_readback', build_id TEXT);
        CREATE INDEX IF NOT EXISTS idx_transcriptions_ts ON transcriptions(ts_epoch);
        CREATE INDEX IF NOT EXISTS idx_transcriptions_session ON transcriptions(session_id);
        CREATE INDEX IF NOT EXISTS idx_connection_events_ts ON connection_events(ts_epoch);
        CREATE INDEX IF NOT EXISTS idx_corrections_ts ON corrections(ts_epoch);
        """)
      if try !columnNames(of: "corrections", in: db).contains("build_id") {
        try SQLiteConnection.exec(db, "ALTER TABLE corrections ADD COLUMN build_id TEXT")
      }
      guard HistoryRetiredColumns.remove(from: db), !HistoryRetiredColumns.hasAny(in: db),
        try requiredTranscriptionColumnNames.isSubset(
          of: columnNames(of: "transcriptions", in: db)),
        try requiredConnectionEventColumnNames.isSubset(
          of: columnNames(of: "connection_events", in: db)),
        try columnNames(of: "corrections", in: db).contains("build_id")
      else { throw HistoryRepositoryError.queryFailed }
      try SQLiteConnection.exec(db, "PRAGMA user_version = \(currentVersion)")
    }
  }
  private static func read<T>(
    _ db: OpaquePointer, _ sql: String, _ values: [SQLiteValue] = [],
    _ row: (OpaquePointer) -> T
  ) throws -> [T] {
    var stmt: OpaquePointer?
    defer { sqlite3_finalize(stmt) }
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
      throw HistoryRepositoryError.queryFailed
    }
    var result: [T] = []
    try SQLiteConnection.each(stmt, values) { result.append(row($0)) }
    return result
  }
  static func userVersion(of db: OpaquePointer) throws -> Int32 {
    guard let version = try read(db, "PRAGMA user_version", [], { sqlite3_column_int($0, 0) }).first
    else { throw HistoryRepositoryError.queryFailed }
    return version
  }
  static func tableExists(_ name: String, in db: OpaquePointer) -> Bool {
    let sql = "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?"
    return (try? read(db, sql, [.text(name)]) { _ in true }.first) == true
  }
  static func columnNames(of table: String, in db: OpaquePointer) throws -> Set<String> {
    try Set(
      read(db, "SELECT name FROM pragma_table_info(?)", [.text(table)]) {
        SQLiteConnection.text($0, 0)
      })
  }
  static func isReadOnly(_ db: OpaquePointer) -> Bool { SQLiteConnection.isReadOnlyError(db) }
}
