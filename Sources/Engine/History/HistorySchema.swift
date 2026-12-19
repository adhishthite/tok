// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation
import SQLite3

/// Canonical schema definition and versioned migrator shared by `HistoryStore` and
/// `HistoryRepository`.
enum HistorySchema {
  static let currentVersion: Int32 = 1

  /// Single canonical definition of all 85 `transcriptions` columns (75 base columns plus
  /// the 10 unique post-processing and split-cost columns). Both `CREATE TABLE` and legacy
  /// `ALTER TABLE ADD COLUMN` derive from this list so they cannot drift.
  static let transcriptionColumns: [(name: String, type: String)] = [
    ("id", "INTEGER"),
    ("ts_utc", "TEXT"),
    ("ts_epoch", "REAL"),
    ("session_id", "TEXT"),
    ("outcome", "TEXT"),
    ("text", "TEXT"),
    ("char_count", "INTEGER"),
    ("word_count", "INTEGER"),
    ("transport", "TEXT"),
    ("model", "TEXT"),
    ("is_live_route", "INTEGER"),
    ("fallback_reason", "TEXT"),
    ("audio_seconds", "REAL"),
    ("first_token_ms", "REAL"),
    ("roundtrip_ms", "REAL"),
    ("capture_finalize_ms", "REAL"),
    ("inject_ms", "REAL"),
    ("total_ms", "REAL"),
    ("injected", "INTEGER"),
    ("input_tokens", "INTEGER"),
    ("output_tokens", "INTEGER"),
    ("tokens_metered", "INTEGER"),
    ("cost_usd", "REAL"),
    ("language_codes", "TEXT"),
    ("smart_mode", "INTEGER"),
    ("vad_mode", "TEXT"),
    ("error", "TEXT"),
    ("app_bundle_id", "TEXT"),
    ("app_name", "TEXT"),
    ("peak_db", "REAL"),
    ("speech_frames", "INTEGER"),
    ("settle_path", "TEXT"),
    ("endpoint_aligned", "INTEGER"),
    ("chunk_ms", "INTEGER"),
    ("silence_flush_ms", "INTEGER"),
    ("build_id", "TEXT"),
    ("input_device", "TEXT"),
    ("input_transport", "TEXT"),
    ("finish_mode", "TEXT"),
    ("event_queue_ms", "REAL"),
    ("ready_ms", "REAL"),
    ("delivery_outcome", "TEXT"),
    ("capture_start_ms", "REAL"),
    ("first_interim_ms", "REAL"),
    ("key_down_epoch", "REAL"),
    ("key_up_epoch", "REAL"),
    ("keep_mic_warm", "INTEGER"),
    ("mic_idle_timeout_s", "INTEGER"),
    ("pre_roll_ms", "INTEGER"),
    ("post_roll_ms", "INTEGER"),
    ("post_roll_max_ms", "INTEGER"),
    ("trail_silence_db", "REAL"),
    ("experiment_tag", "TEXT"),
    ("mic_state_at_keydown", "TEXT"),
    ("ms_since_prev_capture", "REAL"),
    ("preroll_ms_used", "REAL"),
    ("starting_notice_shown", "INTEGER"),
    ("onset_db", "REAL"),
    ("finalize_exit", "TEXT"),
    ("finalize_drain_ms", "REAL"),
    ("trail_wait_ms", "REAL"),
    ("banked_quiet_ms", "REAL"),
    ("quiet_resets", "INTEGER"),
    ("trail_peak_db", "REAL"),
    ("noise_floor_db", "REAL"),
    ("socket_state_at_keydown", "TEXT"),
    ("socket_age_ms", "REAL"),
    ("reconnected_during_turn", "INTEGER"),
    ("hedge_fired", "INTEGER"),
    ("hedge_winner", "TEXT"),
    ("commit_to_last_send_ms", "REAL"),
    ("commit_to_first_msg_ms", "REAL"),
    ("commit_to_final_ms", "REAL"),
    ("commit_to_turn_complete_ms", "REAL"),
    ("quiet_threshold_db", "REAL"),
    ("post_process_status", "TEXT"),
    ("post_process_model", "TEXT"),
    ("post_process_ms", "REAL"),
    ("post_process_input_tokens", "INTEGER"),
    ("post_process_output_tokens", "INTEGER"),
    ("post_process_thinking_tokens", "INTEGER"),
    ("post_process_cost_usd", "REAL"),
    ("post_process_error", "TEXT"),
    ("post_process_app_context", "INTEGER"),
    ("transcription_cost_usd", "REAL"),
  ]

  static let connectionEventColumns: [(name: String, type: String)] = [
    ("id", "INTEGER"),
    ("ts_epoch", "REAL"),
    ("kind", "TEXT"),
    ("turn_open", "INTEGER"),
    ("socket_age_s", "REAL"),
    ("build_id", "TEXT"),
  ]

  private static let freshTranscriptionConstraints: [String: String] = [
    "id": "PRIMARY KEY AUTOINCREMENT",
    "ts_utc": "NOT NULL",
    "ts_epoch": "NOT NULL",
    "session_id": "NOT NULL",
    "outcome": "NOT NULL",
    "char_count": "NOT NULL DEFAULT 0",
    "word_count": "NOT NULL DEFAULT 0",
  ]

  private static let addTranscriptionConstraints: [String: String] = [
    "char_count": "NOT NULL DEFAULT 0",
    "word_count": "NOT NULL DEFAULT 0",
  ]

  private static let freshConnectionEventConstraints: [String: String] = [
    "id": "PRIMARY KEY AUTOINCREMENT",
    "ts_epoch": "NOT NULL",
    "kind": "NOT NULL",
  ]

  static let requiredTranscriptionColumnNames = Set(transcriptionColumns.map(\.name))
  static let requiredConnectionEventColumnNames = Set(connectionEventColumns.map(\.name))

  private static let createTablesSQL: String = {
    let transcriptions = columnDefinitions(
      transcriptionColumns, constraints: freshTranscriptionConstraints)
    let events = columnDefinitions(
      connectionEventColumns, constraints: freshConnectionEventConstraints)
    return """
      CREATE TABLE IF NOT EXISTS transcriptions (
      \(transcriptions)
      );
      CREATE TABLE IF NOT EXISTS connection_events (
      \(events)
      );
      CREATE TABLE IF NOT EXISTS corrections (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        ts_utc TEXT NOT NULL,
        ts_epoch REAL NOT NULL,
        session_id TEXT NOT NULL,
        wrong_text TEXT NOT NULL,
        right_text TEXT NOT NULL,
        app_name TEXT,
        source TEXT NOT NULL DEFAULT 'ax_readback',
        build_id TEXT
      );
      """
  }()

  // Never shown in UI; connection_events is a diagnostics-only lifecycle trace for the Live
  // socket (connect/reconnect/rotate/wake, lost, closed), pruned and cleared alongside
  // transcriptions and corrections.
  private static let createIndexesSQL = """
    CREATE INDEX IF NOT EXISTS idx_transcriptions_ts ON transcriptions(ts_epoch);
    CREATE INDEX IF NOT EXISTS idx_transcriptions_session ON transcriptions(session_id);
    CREATE INDEX IF NOT EXISTS idx_connection_events_ts ON connection_events(ts_epoch);
    CREATE INDEX IF NOT EXISTS idx_corrections_ts ON corrections(ts_epoch);
    """

  /// Migrates `db` to `currentVersion` when `PRAGMA user_version` is behind.
  /// Inspects table schemas before issuing `ALTER TABLE` so version 0 upgrades produce no
  /// duplicate-column errors, and skips all migration work once `user_version >= 1`.
  /// Rolls back the entire transaction on any failure or incomplete verification.
  static func migrate(_ db: OpaquePointer) throws {
    if try userVersion(of: db) >= currentVersion { return }

    // Set secure_delete before entering the write transaction so freed pages from dropped
    // retired columns are zeroed.
    if HistoryRetiredColumns.hasAny(in: db) {
      sqlite3_exec(db, "PRAGMA secure_delete=ON;", nil, nil, nil)
    }

    try exec(db, "BEGIN IMMEDIATE")
    var committed = false
    defer {
      if !committed && sqlite3_get_autocommit(db) == 0 {
        sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
      }
    }

    // Recheck under the write lock in case another connection completed migration first.
    if try userVersion(of: db) >= currentVersion {
      try exec(db, "COMMIT")
      committed = true
      return
    }

    try exec(db, createTablesSQL)

    let existingTranscriptions = try columnNames(of: "transcriptions", in: db)
    for column in transcriptionColumns where column.name != "id" {
      if existingTranscriptions.contains(column.name) { continue }
      let suffix = addTranscriptionConstraints[column.name].map { " \($0)" } ?? ""
      try exec(db, "ALTER TABLE transcriptions ADD COLUMN \(column.name) \(column.type)\(suffix)")
    }

    let existingCorrections = try columnNames(of: "corrections", in: db)
    if !existingCorrections.contains("build_id") {
      try exec(db, "ALTER TABLE corrections ADD COLUMN build_id TEXT")
    }

    let existingEvents = try columnNames(of: "connection_events", in: db)
    for column in connectionEventColumns where column.name != "id" {
      if existingEvents.contains(column.name) { continue }
      try exec(db, "ALTER TABLE connection_events ADD COLUMN \(column.name) \(column.type)")
    }

    try exec(db, createIndexesSQL)

    let retiredCleared = HistoryRetiredColumns.remove(from: db)

    let verifiedTranscriptions = try columnNames(of: "transcriptions", in: db)
    let verifiedCorrections = try columnNames(of: "corrections", in: db)
    let verifiedEvents = try columnNames(of: "connection_events", in: db)
    guard
      requiredTranscriptionColumnNames.isSubset(of: verifiedTranscriptions),
      verifiedCorrections.contains("build_id"),
      requiredConnectionEventColumnNames.isSubset(of: verifiedEvents),
      retiredCleared,
      !HistoryRetiredColumns.hasAny(in: db)
    else {
      throw HistoryRepositoryError.queryFailed
    }

    try exec(db, "PRAGMA user_version = \(currentVersion);")
    try exec(db, "COMMIT")
    committed = true
  }

  static func userVersion(of db: OpaquePointer) throws -> Int32 {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, "PRAGMA user_version;", -1, &statement, nil) == SQLITE_OK,
      let statement
    else {
      sqlite3_finalize(statement)
      throw HistoryRepositoryError.queryFailed
    }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW else {
      throw HistoryRepositoryError.queryFailed
    }
    return sqlite3_column_int(statement, 0)
  }

  static func tableExists(_ name: String, in db: OpaquePointer) -> Bool {
    var statement: OpaquePointer?
    guard
      sqlite3_prepare_v2(
        db, "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", -1, &statement, nil)
        == SQLITE_OK, let statement
    else {
      sqlite3_finalize(statement)
      return false
    }
    defer { sqlite3_finalize(statement) }
    sqlite3_bind_text(statement, 1, name, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    return sqlite3_step(statement) == SQLITE_ROW
  }

  static func columnNames(of table: String, in db: OpaquePointer) throws -> Set<String> {
    var statement: OpaquePointer?
    guard
      sqlite3_prepare_v2(db, "PRAGMA table_info(\(table))", -1, &statement, nil) == SQLITE_OK,
      let statement
    else {
      sqlite3_finalize(statement)
      throw HistoryRepositoryError.queryFailed
    }
    defer { sqlite3_finalize(statement) }
    var result: Set<String> = []
    var status = sqlite3_step(statement)
    while status == SQLITE_ROW {
      if let name = sqlite3_column_text(statement, 1) { result.insert(String(cString: name)) }
      status = sqlite3_step(statement)
    }
    guard status == SQLITE_DONE else { throw HistoryRepositoryError.queryFailed }
    return result
  }

  static func isReadOnly(_ db: OpaquePointer) -> Bool {
    (sqlite3_errcode(db) & 0xFF) == SQLITE_READONLY
  }

  private static func columnDefinitions(
    _ columns: [(name: String, type: String)], constraints: [String: String]
  ) -> String {
    columns.map { column in
      let suffix = constraints[column.name].map { " \($0)" } ?? ""
      return "  \(column.name) \(column.type)\(suffix)"
    }.joined(separator: ",\n")
  }

  private static func exec(_ db: OpaquePointer, _ sql: String) throws {
    let code = sqlite3_exec(db, sql, nil, nil, nil)
    guard code == SQLITE_OK else {
      throw (code & 0xFF) == SQLITE_READONLY
        ? HistoryRepositoryError.databaseUnavailable : HistoryRepositoryError.queryFailed
    }
  }
}
