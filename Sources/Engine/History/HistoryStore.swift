// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AVFoundation
import AppKit
import AudioToolbox
import Carbon
import CoreAudio
import Foundation
import IOKit
import Network
import SQLite3

public final class HistoryStore {
  private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

  let queue = DispatchQueue(label: "com.adhishthite.tok.history", qos: .utility)
  var db: OpaquePointer?
  private var dbIdentity: SQLiteFileIdentity?
  private var sidecars: SQLiteFileSidecars?
  private var insertTranscriptionStmt: OpaquePointer?
  private var updateUsageStmt: OpaquePointer?
  private var insertCorrectionStmt: OpaquePointer?
  private var insertConnectionEventStmt: OpaquePointer?
  // Latched only by open and schema failures, and only after a second attempt. A single bad
  // insert must never silence history for the rest of the session.
  var failed = false
  private var openFailures = 0
  private var reportedError = false
  /// Called on `queue` with a short human message when a row is finally lost, and with nil
  /// after the next successful write. Set it before the first record().
  var onError: ((String?) -> Void)?
  private static let busyMessage =
    "History could not be saved. The database is busy or unavailable."
  private let dbPath: String
  private let sessionId = UUID().uuidString
  private let isoFormatter = ISO8601DateFormatter()
  private var recentTurns: [(token: UUID, rowID: Int64, prices: HotSettings?)] = []
  /// Usage whose row does not exist yet, oldest first. On `queue`.
  private var pendingUsage: [(token: UUID, usage: TurnUsage)] = []
  private static let recentTurnLimit = 64

  // A/B knob values, constant per process, stamped onto every row so experiment eras are
  // separable by config rather than by timestamp archaeology; buildId adds the git commit
  // for slicing bug reports by exactly which code produced a row.
  let endpointAligned: Bool
  let chunkMs: Int
  let silenceFlushMs: Int
  private let buildId: String?
  // Effective capture-timing knobs for this engine instance, stamped on every row
  // the same way endpointAligned/chunkMs/silenceFlushMs are: constant per process, so
  // measurements can be sliced by exactly which config produced them without restarting.
  let keepMicWarm: Bool
  let micIdleTimeoutSec: Int
  let preRollMs: Int
  let postRollMs: Int
  let postRollMaxMs: Int
  let trailSilenceDb: Double

  var path: String { dbPath }

  static func resolvedPath(_ config: EngineConfiguration) -> String {
    let rawPath =
      config.historyDbPath.isEmpty
      ? "~/Library/Application Support/Tok/history.db" : config.historyDbPath
    return (rawPath as NSString).expandingTildeInPath
  }

  public init(config: EngineConfiguration) {
    self.dbPath = Self.resolvedPath(config)
    self.endpointAligned = config.wsEndpointAligned
    self.chunkMs = config.chunkMs
    self.silenceFlushMs = config.silenceFlushMs
    self.buildId = config.buildId.isEmpty ? nil : config.buildId
    self.keepMicWarm = config.keepMicrophoneWarm
    self.micIdleTimeoutSec = config.micIdleTimeoutSec
    self.preRollMs = config.preRollMs
    self.postRollMs = config.postRollMs
    self.postRollMaxMs = config.postRollMaxMs
    self.trailSilenceDb = config.trailSilenceDb
  }

  private func validateIdentity() -> Bool {
    if db != nil {
      if let currentIdentity = SQLiteFileIdentity(path: dbPath), currentIdentity == dbIdentity {
        return true
      }
      // Discard cached statements and row IDs belonging to the superseded file.
      closeHandle(checkpoint: false, clearPendingUsage: false)
    }
    do {
      try sidecars?.removeIfUnchanged()
      sidecars = nil
      return true
    } catch {
      Log.warn("HISTORY", "Could not detach the stale history journal.")
      return false
    }
  }

  // Called on-queue before writes. Reopens when the file at dbPath was unlinked or replaced.
  private func openIfNeeded() {
    guard validateIdentity(), db == nil, !failed else { return }

    let dir = (dbPath as NSString).deletingLastPathComponent
    do {
      try FileManager.default.createDirectory(
        atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    } catch {
      markOpenFailure("Failed to create history directory \(dir): \(error.localizedDescription)")
      return
    }

    let preOpenIdentity = SQLiteFileIdentity(path: dbPath)
    var handle: OpaquePointer?
    let openResult = sqlite3_open_v2(
      dbPath, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
    guard openResult == SQLITE_OK, let opened = handle else {
      let msg =
        handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown sqlite3_open_v2 error"
      markOpenFailure("Failed to open history DB at \(dbPath): \(msg)")
      if let handle = handle { sqlite3_close(handle) }
      return
    }
    guard let postOpenIdentity = SQLiteFileIdentity(path: dbPath),
      preOpenIdentity == nil || postOpenIdentity == preOpenIdentity
    else {
      markOpenFailure("History DB file changed while opening \(dbPath); will retry.")
      sqlite3_close(opened)
      return
    }
    chmod(dbPath, 0o600)

    if sqlite3_exec(opened, "PRAGMA busy_timeout=2000;", nil, nil, nil) != SQLITE_OK {
      markOpenFailure(
        "Failed to set history DB busy timeout: \(String(cString: sqlite3_errmsg(opened)))")
      sqlite3_close(opened)
      return
    }
    if sqlite3_exec(opened, "PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL;", nil, nil, nil)
      != SQLITE_OK
    {
      markOpenFailure(
        "Failed to set history DB pragmas: \(String(cString: sqlite3_errmsg(opened)))")
      sqlite3_close(opened)
      return
    }

    do {
      try HistorySchema.migrate(opened)
    } catch {
      markOpenFailure(
        "Could not prepare history schema: \(String(cString: sqlite3_errmsg(opened)))")
      sqlite3_close(opened)
      return
    }
    guard let verifiedIdentity = SQLiteFileIdentity(path: dbPath),
      verifiedIdentity == postOpenIdentity
    else {
      markOpenFailure("History DB file changed during migration at \(dbPath); will retry.")
      sqlite3_close(opened)
      return
    }
    db = opened
    dbIdentity = verifiedIdentity
    sidecars = SQLiteFileSidecars(path: dbPath)
  }

  private func finalizeStatements() {
    sqlite3_finalize(insertTranscriptionStmt)
    sqlite3_finalize(updateUsageStmt)
    sqlite3_finalize(insertCorrectionStmt)
    sqlite3_finalize(insertConnectionEventStmt)
    insertTranscriptionStmt = nil
    updateUsageStmt = nil
    insertCorrectionStmt = nil
    insertConnectionEventStmt = nil
  }

  private func closeHandle(checkpoint: Bool, clearPendingUsage: Bool) {
    finalizeStatements()
    if let handle = db {
      if checkpoint {
        sqlite3_wal_checkpoint_v2(handle, nil, SQLITE_CHECKPOINT_PASSIVE, nil, nil)
        sidecars = nil
      }
      sqlite3_close(handle)
    }
    db = nil
    dbIdentity = nil
    recentTurns.removeAll()
    if clearPendingUsage { pendingUsage.removeAll() }
  }

  private func cachedStatement(
    _ slot: inout OpaquePointer?, db: OpaquePointer, sql: String, label: String
  ) -> (statement: OpaquePointer?, code: Int32) {
    if let existing = slot { return (existing, SQLITE_OK) }
    var stmt: OpaquePointer?
    let prepared = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
    guard prepared == SQLITE_OK, let stmt else {
      Log.warn("HISTORY", "Failed to prepare \(label): \(String(cString: sqlite3_errmsg(db)))")
      sqlite3_finalize(stmt)
      return (nil, prepared)
    }
    slot = stmt
    return (stmt, SQLITE_OK)
  }

  deinit {
    finalizeStatements()
    if let db { sqlite3_close(db) }
  }

  // Open and schema failures still latch, but the next record() gets one more attempt: a
  // directory or file that was unavailable at launch is often available a moment later.
  private func markOpenFailure(_ message: String) {
    openFailures += 1
    failed = openFailures > 1
    Log.warn("HISTORY", message)
  }

  // SQLITE_BUSY and SQLITE_LOCKED mean another connection holds the write lock, which is
  // transient: retry the row on this queue before giving up on it alone. Runs after the
  // connection's own 2 s busy timeout has already expired, so the backoff is short.
  private func withInsertRetry(_ attempt: () -> Int32) -> Bool {
    let backoffMicroseconds: [UInt32] = [50_000, 200_000]
    for index in 0...backoffMicroseconds.count {
      let code = attempt()
      if code == SQLITE_DONE { return true }
      guard code == SQLITE_BUSY || code == SQLITE_LOCKED, index < backoffMicroseconds.count else {
        return false
      }
      usleep(backoffMicroseconds[index])
    }
    return false
  }

  // Only transitions are reported, so a healthy session stays silent and a broken one
  // reports once.
  private func report(success: Bool) {
    if success {
      guard reportedError else { return }
      reportedError = false
      onError?(nil)
    } else {
      guard !reportedError else { return }
      reportedError = true
      onError?(Self.busyMessage)
    }
  }

  private func bindText(_ stmt: OpaquePointer?, _ idx: Int32, _ value: String?) {
    if let value = value {
      sqlite3_bind_text(stmt, idx, value, -1, Self.sqliteTransient)
    } else {
      sqlite3_bind_null(stmt, idx)
    }
  }

  private func bindDouble(_ stmt: OpaquePointer?, _ idx: Int32, _ value: Double?) {
    if let value = value {
      sqlite3_bind_double(stmt, idx, value)
    } else {
      sqlite3_bind_null(stmt, idx)
    }
  }

  private func bindInt(_ stmt: OpaquePointer?, _ idx: Int32, _ value: Int?) {
    if let value = value {
      sqlite3_bind_int64(stmt, idx, Int64(value))
    } else {
      sqlite3_bind_null(stmt, idx)
    }
  }

  private func bindBool(_ stmt: OpaquePointer?, _ idx: Int32, _ value: Bool?) {
    if let value = value {
      sqlite3_bind_int(stmt, idx, value ? 1 : 0)
    } else {
      sqlite3_bind_null(stmt, idx)
    }
  }

  /// `token` is the turn's identity, which lets updateTurnUsage find the row later. Usage that
  /// arrived before the row is written with it, in the same insert.
  public func record(_ entry: TurnRecord, token: UUID? = nil, prices: HotSettings? = nil) {
    queue.async { [weak self] in
      guard let self = self else { return }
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
      let ok = self.withInsertRetry { self.insertTranscription(db, entry) }
      if ok, let token {
        self.recentTurns.removeAll { $0.token == token }
        self.recentTurns.append((token, sqlite3_last_insert_rowid(db), prices))
        if self.recentTurns.count > Self.recentTurnLimit { self.recentTurns.removeFirst() }
      }
      self.report(success: ok)
    }
  }

  /// Adds usage the service reported after the turn settled. It can arrive before the row,
  /// because cleanup delays record(), so an unknown token waits for its record(). Rows the live
  /// route did not settle are left alone.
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
      self.report(
        success: self.withInsertRetry {
          self.updateUsage(db, turn.rowID, usage.priced(using: turn.prices))
        })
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

  private func updateUsage(_ db: OpaquePointer, _ rowID: Int64, _ usage: TurnUsage) -> Int32 {
    let (prepared, code) = cachedStatement(
      &updateUsageStmt, db: db, sql: Self.updateUsageSQL, label: "usage update")
    guard let stmt = prepared else { return code }
    defer {
      sqlite3_reset(stmt)
      sqlite3_clear_bindings(stmt)
    }
    bindInt(stmt, 1, usage.inputTokens)
    bindInt(stmt, 2, usage.outputTokens)
    bindBool(stmt, 3, usage.isMetered)
    bindDouble(stmt, 4, usage.transcriptionCostUSD)
    sqlite3_bind_int64(stmt, 5, rowID)
    return sqlite3_step(stmt)
  }

  private static let insertTranscriptionSQL = """
    INSERT INTO transcriptions (
      ts_utc, ts_epoch, session_id, outcome, text, char_count, word_count,
      transport, model, is_live_route, fallback_reason, audio_seconds,
      first_token_ms, roundtrip_ms, capture_finalize_ms, inject_ms, total_ms,
      injected, input_tokens, output_tokens, tokens_metered, cost_usd,
      language_codes, smart_mode, vad_mode, error, app_bundle_id, app_name,
      peak_db, speech_frames, settle_path, endpoint_aligned, chunk_ms, silence_flush_ms,
      build_id, input_device, input_transport, finish_mode, event_queue_ms, ready_ms, delivery_outcome,
      post_process_status, post_process_model, post_process_ms, post_process_input_tokens,
      post_process_output_tokens, post_process_thinking_tokens, post_process_cost_usd,
      post_process_error, post_process_app_context, transcription_cost_usd,
      capture_start_ms, first_interim_ms,
      key_down_epoch, key_up_epoch, keep_mic_warm, mic_idle_timeout_s, pre_roll_ms,
      post_roll_ms, post_roll_max_ms, trail_silence_db, experiment_tag, mic_state_at_keydown,
      ms_since_prev_capture, preroll_ms_used, starting_notice_shown, onset_db,
      finalize_exit, finalize_drain_ms, trail_wait_ms, banked_quiet_ms, quiet_resets,
      trail_peak_db, noise_floor_db,
      socket_state_at_keydown, socket_age_ms, reconnected_during_turn, hedge_fired,
      hedge_winner, commit_to_last_send_ms, commit_to_first_msg_ms, commit_to_final_ms,
      commit_to_turn_complete_ms, quiet_threshold_db
    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    """

  // Returns the sqlite result code of the step (or of a failed prepare) so the caller can
  // decide whether the failure is worth retrying.
  private func insertTranscription(_ db: OpaquePointer, _ r: TurnRecord) -> Int32 {
    let (prepared, code) = cachedStatement(
      &insertTranscriptionStmt, db: db, sql: Self.insertTranscriptionSQL, label: "history insert")
    guard let stmt = prepared else { return code }
    defer {
      sqlite3_reset(stmt)
      sqlite3_clear_bindings(stmt)
    }

    let now = Date()
    self.bindText(stmt, 1, isoFormatter.string(from: now))
    self.bindDouble(stmt, 2, now.timeIntervalSince1970)
    self.bindText(stmt, 3, self.sessionId)
    self.bindText(stmt, 4, r.outcome)
    self.bindText(stmt, 5, r.text)
    self.bindInt(stmt, 6, r.charCount)
    self.bindInt(stmt, 7, r.wordCount)
    self.bindText(stmt, 8, r.transport)
    self.bindText(stmt, 9, r.model)
    self.bindBool(stmt, 10, r.isLiveRoute)
    self.bindText(stmt, 11, r.fallbackReason)
    self.bindDouble(stmt, 12, r.audioSeconds)
    self.bindDouble(stmt, 13, r.firstTokenMs)
    self.bindDouble(stmt, 14, r.roundtripMs)
    self.bindDouble(stmt, 15, r.captureFinalizeMs)
    self.bindDouble(stmt, 16, r.injectMs)
    self.bindDouble(stmt, 17, r.totalMs)
    self.bindBool(stmt, 18, r.injected)
    self.bindInt(stmt, 19, r.inputTokens)
    self.bindInt(stmt, 20, r.outputTokens)
    self.bindBool(stmt, 21, r.tokensMetered)
    self.bindDouble(stmt, 22, r.costUSD)
    self.bindText(stmt, 23, r.languageCodes)
    self.bindBool(stmt, 24, r.smartMode)
    self.bindText(stmt, 25, r.vadMode)
    self.bindText(stmt, 26, r.error)
    self.bindText(stmt, 27, r.appBundleId)
    self.bindText(stmt, 28, r.appName)
    self.bindDouble(stmt, 29, r.peakDb)
    self.bindInt(stmt, 30, r.speechFrames)
    self.bindText(stmt, 31, r.settlePath)
    self.bindBool(stmt, 32, self.endpointAligned)
    self.bindInt(stmt, 33, self.chunkMs)
    self.bindInt(stmt, 34, self.silenceFlushMs)
    self.bindText(stmt, 35, self.buildId)
    self.bindText(stmt, 36, r.inputDevice)
    self.bindText(stmt, 37, r.inputTransport)
    self.bindText(stmt, 38, r.finishMode)
    self.bindDouble(stmt, 39, r.eventQueueMs)
    self.bindDouble(stmt, 40, r.readyMs)
    self.bindText(stmt, 41, r.deliveryOutcome)
    self.bindText(stmt, 42, r.postProcessing?.status)
    self.bindText(stmt, 43, r.postProcessing?.model)
    self.bindDouble(stmt, 44, r.postProcessing?.latencyMs)
    self.bindInt(stmt, 45, r.postProcessing?.inputTokens)
    self.bindInt(stmt, 46, r.postProcessing?.outputTokens)
    self.bindInt(stmt, 47, r.postProcessing?.thinkingTokens)
    self.bindDouble(stmt, 48, r.postProcessing?.costUSD)
    self.bindText(stmt, 49, r.postProcessing?.errorCode)
    self.bindBool(stmt, 50, r.postProcessing?.appContextUsed)
    self.bindDouble(stmt, 51, r.transcriptionCostUSD)
    self.bindDouble(stmt, 52, r.captureStartMs)
    self.bindDouble(stmt, 53, r.firstInterimMs)
    self.bindDouble(stmt, 54, r.keyDownEpoch)
    self.bindDouble(stmt, 55, r.keyUpEpoch)
    self.bindBool(stmt, 56, self.keepMicWarm)
    self.bindInt(stmt, 57, self.micIdleTimeoutSec)
    self.bindInt(stmt, 58, self.preRollMs)
    self.bindInt(stmt, 59, self.postRollMs)
    self.bindInt(stmt, 60, self.postRollMaxMs)
    self.bindDouble(stmt, 61, self.trailSilenceDb)
    self.bindText(stmt, 62, r.experimentTag)
    self.bindText(stmt, 63, r.micStateAtKeydown)
    self.bindDouble(stmt, 64, r.msSincePrevCapture)
    self.bindDouble(stmt, 65, r.prerollMsUsed)
    self.bindBool(stmt, 66, r.startingNoticeShown)
    self.bindDouble(stmt, 67, r.onsetDb)
    self.bindText(stmt, 68, r.finalizeExit)
    self.bindDouble(stmt, 69, r.finalizeDrainMs)
    self.bindDouble(stmt, 70, r.trailWaitMs)
    self.bindDouble(stmt, 71, r.bankedQuietMs)
    self.bindInt(stmt, 72, r.quietResets)
    self.bindDouble(stmt, 73, r.trailPeakDb)
    self.bindDouble(stmt, 74, r.noiseFloorDb)
    self.bindText(stmt, 75, r.socketStateAtKeydown)
    self.bindDouble(stmt, 76, r.socketAgeMs)
    self.bindBool(stmt, 77, r.reconnectedDuringTurn)
    self.bindBool(stmt, 78, r.hedgeFired)
    self.bindText(stmt, 79, r.hedgeWinner)
    self.bindDouble(stmt, 80, r.commitToLastSendMs)
    self.bindDouble(stmt, 81, r.commitToFirstMsgMs)
    self.bindDouble(stmt, 82, r.commitToFinalMs)
    self.bindDouble(stmt, 83, r.commitToTurnCompleteMs)
    self.bindDouble(stmt, 84, r.quietThresholdDb)

    let stepped = sqlite3_step(stmt)
    if stepped != SQLITE_DONE {
      Log.warn("HISTORY", "Failed to insert history row: \(String(cString: sqlite3_errmsg(db)))")
    }
    return stepped
  }

  // Typed-correction observation from CorrectionWatcher: only the changed word pair is
  // stored, never the surrounding field content. Fire-and-forget like record().
  func recordCorrection(wrong: String, right: String, appName: String) {
    queue.async { [weak self] in
      guard let self = self else { return }
      self.openIfNeeded()
      guard let db = self.db else { return }
      // Corrections share the row-level retry but never raise onError: they are a learning
      // signal, not the user's transcript.
      _ = self.withInsertRetry {
        self.insertCorrection(db, wrong: wrong, right: right, appName: appName)
      }
    }
  }

  private static let insertCorrectionSQL = """
    INSERT INTO corrections (ts_utc, ts_epoch, session_id, wrong_text, right_text, app_name, build_id)
    VALUES (?, ?, ?, ?, ?, ?, ?)
    """

  private func insertCorrection(
    _ db: OpaquePointer, wrong: String, right: String, appName: String
  ) -> Int32 {
    let (prepared, code) = cachedStatement(
      &insertCorrectionStmt, db: db, sql: Self.insertCorrectionSQL, label: "correction insert")
    guard let stmt = prepared else { return code }
    defer {
      sqlite3_reset(stmt)
      sqlite3_clear_bindings(stmt)
    }
    let now = Date()
    bindText(stmt, 1, isoFormatter.string(from: now))
    bindDouble(stmt, 2, now.timeIntervalSince1970)
    bindText(stmt, 3, sessionId)
    bindText(stmt, 4, wrong)
    bindText(stmt, 5, right)
    bindText(stmt, 6, appName.isEmpty ? nil : appName)
    bindText(stmt, 7, buildId)
    let stepped = sqlite3_step(stmt)
    if stepped != SQLITE_DONE {
      Log.warn(
        "HISTORY", "Failed to insert correction row: \(String(cString: sqlite3_errmsg(db)))")
    }
    return stepped
  }

  // Connection lifecycle telemetry: never shown in UI, so it never raises onError
  // and never touches PRIVACY_MODE (transcriptions do not gate on it either; there is no
  // transcript text or app/device name in a connection_events row to begin with).
  // Fire-and-forget on the history queue, exactly like record(): the caller (GeminiLiveClient,
  // through DictationEngine's callback) may be running on main or a client-internal queue,
  // and must never block waiting for this write.
  func recordConnectionEvent(kind: String, turnOpen: Bool, socketAgeS: Double?) {
    queue.async { [weak self] in
      guard let self = self else { return }
      self.openIfNeeded()
      guard let db = self.db else { return }
      _ = self.withInsertRetry {
        self.insertConnectionEvent(db, kind: kind, turnOpen: turnOpen, socketAgeS: socketAgeS)
      }
    }
  }

  private static let insertConnectionEventSQL = """
    INSERT INTO connection_events (ts_epoch, kind, turn_open, socket_age_s, build_id)
    VALUES (?, ?, ?, ?, ?)
    """

  private func insertConnectionEvent(
    _ db: OpaquePointer, kind: String, turnOpen: Bool, socketAgeS: Double?
  ) -> Int32 {
    let (prepared, code) = cachedStatement(
      &insertConnectionEventStmt, db: db, sql: Self.insertConnectionEventSQL,
      label: "connection event insert")
    guard let stmt = prepared else { return code }
    defer {
      sqlite3_reset(stmt)
      sqlite3_clear_bindings(stmt)
    }
    bindDouble(stmt, 1, Date().timeIntervalSince1970)
    bindText(stmt, 2, kind)
    bindBool(stmt, 3, turnOpen)
    bindDouble(stmt, 4, socketAgeS)
    bindText(stmt, 5, buildId)
    let stepped = sqlite3_step(stmt)
    if stepped != SQLITE_DONE {
      Log.warn(
        "HISTORY", "Failed to insert connection event: \(String(cString: sqlite3_errmsg(db)))")
    }
    return stepped
  }

  public func close() {
    queue.sync {
      guard self.validateIdentity(), self.db != nil else { return }
      self.closeHandle(checkpoint: true, clearPendingUsage: true)
    }
  }
}
