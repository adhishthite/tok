// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
import SQLite3

struct SQLiteFileIdentity: Equatable, Sendable {
  let (device, inode): (dev_t, ino_t)
  init(device: dev_t, inode: ino_t) {
    (self.device, self.inode) = (device, inode)
  }
  init?(path: String) {
    var info = Darwin.stat()
    guard stat(path, &info) == 0 else { return nil }
    self.init(device: info.st_dev, inode: info.st_ino)
  }
  init?(url: URL) {
    guard url.isFileURL else { return nil }
    self.init(path: url.path)
  }
}

struct SQLiteFileSidecars {
  private let files: [(url: URL, identity: SQLiteFileIdentity)]
  init(path: String) {
    files = ["-wal", "-shm"].compactMap { suffix in
      let url = URL(fileURLWithPath: path + suffix)
      return SQLiteFileIdentity(url: url).map { (url, $0) }
    }
  }
  var isComplete: Bool { files.count == 2 }
  func removeIfUnchanged() throws {
    for (url, identity) in files where SQLiteFileIdentity(url: url) == identity {
      do {
        try FileManager.default.removeItem(at: url)
      } catch let error as CocoaError where error.code == .fileNoSuchFile {
        continue
      }
    }
  }
}

enum SQLiteValue: Sendable {
  case text(String?)
  case int(Int?)
  case int64(Int64?)
  case double(Double?)
  case bool(Bool?)
  func bind(to stmt: OpaquePointer, index: Int32) {
    switch self {
    case .text(let v?): sqlite3_bind_text(stmt, index, v, -1, SQLiteConnection.transient)
    case .int(let v?): sqlite3_bind_int64(stmt, index, Int64(v))
    case .int64(let v?): sqlite3_bind_int64(stmt, index, v)
    case .double(let v?) where v.isFinite: sqlite3_bind_double(stmt, index, v)
    case .bool(let v?): sqlite3_bind_int(stmt, index, v ? 1 : 0)
    default: sqlite3_bind_null(stmt, index)
    }
  }
}

enum SQLiteOpenError: Error {
  case directoryFailed(Error)
  case openFailed(String)
  case readOnly
  case identityChanged
  case pragmaFailed(String)
  case migrationFailed(Error)
  case sidecarCleanupFailed(Error)
}

// Confined to the owning queue. Track sidecar identities to avoid deleting a replacement's WAL.
final class SQLiteConnection {
  static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
  static let defaultBusyTimeoutMs: Int32 = 2000
  let (path, busyTimeoutMs): (String, Int32)
  private(set) var handle: OpaquePointer?
  private(set) var identity: SQLiteFileIdentity?
  private(set) var isReadOnly = false
  private(set) var needsSecureCheckpoint = false
  private var sidecars: SQLiteFileSidecars?
  private var statementCache: [String: OpaquePointer] = [:]
  init(path: String, busyTimeoutMs: Int32 = defaultBusyTimeoutMs) {
    (self.path, self.busyTimeoutMs) = (path, busyTimeoutMs)
  }
  deinit { close(checkpoint: nil) }
  private func detach() throws -> Bool {
    let invalid = handle != nil
    if invalid, let identity, SQLiteFileIdentity(path: path) == identity { return false }
    if invalid { close(checkpoint: nil) }
    do { try sidecars?.removeIfUnchanged() } catch {
      throw SQLiteOpenError.sidecarCleanupFailed(error)
    }
    sidecars = nil
    return invalid
  }
  @discardableResult
  func validateIdentity() -> (ok: Bool, invalidated: Bool) {
    let wasOpen = handle != nil
    do { return (true, try detach()) } catch { return (false, wasOpen) }
  }
  private static func connect(_ path: String, _ flags: Int32, _ timeout: Int32) throws
    -> OpaquePointer
  {
    var raw: OpaquePointer?
    guard sqlite3_open_v2(path, &raw, flags, nil) == SQLITE_OK, let db = raw else {
      defer { sqlite3_close(raw) }
      throw SQLiteOpenError.openFailed(raw.map(lastError) ?? "unknown sqlite3_open_v2 error")
    }
    guard sqlite3_busy_timeout(db, timeout) == SQLITE_OK else {
      defer { sqlite3_close(db) }
      throw SQLiteOpenError.pragmaFailed(lastError(db))
    }
    return db
  }
  func open(
    create: Bool, readOnlyAllowed: Bool, fullMutex: Bool = true, chmodExisting: Bool = false,
    migrate: ((OpaquePointer) throws -> Void)? = nil
  ) throws -> OpaquePointer? {
    _ = try detach()
    if let handle {
      if readOnlyAllowed || !isReadOnly { return handle }
      close(checkpoint: nil)
      sidecars = nil
    }
    let mutex = fullMutex ? SQLITE_OPEN_FULLMUTEX : 0
    let flags = SQLITE_OPEN_READWRITE | mutex | (create ? SQLITE_OPEN_CREATE : 0)
    for attempt in 0...1 {
      let before = SQLiteFileIdentity(path: path)
      guard create || before != nil else { return nil }
      let secure = before == nil || chmodExisting
      if create && secure {
        do {
          try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch { throw SQLiteOpenError.directoryFailed(error) }
      }
      var fallback = readOnlyAllowed && before != nil
      for mode in [flags, SQLITE_OPEN_READONLY | mutex] {
        let read = mode != flags
        do {
          let db = try Self.connect(path, mode, busyTimeoutMs)
          defer { if handle == nil { sqlite3_close(db) } }
          guard let file = SQLiteFileIdentity(path: path), before == nil || before == file else {
            throw SQLiteOpenError.identityChanged
          }
          let ro = read || sqlite3_db_readonly(db, "main") != 0
          if ro && !readOnlyAllowed { throw SQLiteOpenError.readOnly }
          if !ro {
            if secure { chmod(path, 0o600) }
            let sql = "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;"
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
              fallback =
                fallback && [SQLITE_READONLY, SQLITE_CANTOPEN].contains(sqlite3_errcode(db) & 255)
              throw SQLiteOpenError.pragmaFailed(Self.lastError(db))
            }
            do { try migrate?(db) } catch {
              fallback =
                fallback
                && (Self.isReadOnlyError(db)
                  || (error as? HistoryRepositoryError) == .databaseUnavailable)
              throw SQLiteOpenError.migrationFailed(error)
            }
          }
          guard SQLiteFileIdentity(path: path) == file else {
            throw SQLiteOpenError.identityChanged
          }
          (handle, identity, isReadOnly) = (db, file, ro)
          sidecars = SQLiteFileSidecars(path: path)
          return db
        } catch SQLiteOpenError.identityChanged where attempt == 0 && (!create || read) {
          break
        } catch SQLiteOpenError.identityChanged { throw SQLiteOpenError.identityChanged } catch {
          if read || !fallback { throw error }
        }
      }
    }
    throw SQLiteOpenError.identityChanged
  }
  static func openReadOnlyQuery(path: String, busyTimeoutMs: Int32 = defaultBusyTimeoutMs)
    -> OpaquePointer?
  {
    for flags in [SQLITE_OPEN_READONLY, SQLITE_OPEN_READWRITE] {
      if flags == SQLITE_OPEN_READWRITE,
        ["-wal", "-shm"].allSatisfy({ FileManager.default.fileExists(atPath: path + $0) })
      {
        break
      }
      guard let db = try? connect(path, flags, busyTimeoutMs) else { continue }
      let sql = "PRAGMA query_only=ON; SELECT count(*) FROM sqlite_schema;"
      if sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK { return db }
      sqlite3_close(db)
    }
    return nil
  }
  func finalizeStatements() {
    for stmt in statementCache.values { sqlite3_finalize(stmt) }
    statementCache.removeAll()
  }
  func close(checkpoint mode: Int32?) {
    finalizeStatements()
    if let db = handle {
      if needsSecureCheckpoint, !isReadOnly {
        if Self.checkpoint(db) {
          sidecars = nil
        } else {
          Log.warn(
            "HISTORY",
            "Secure checkpoint still blocked on close; deleted content may remain in WAL.")
        }
      } else if let mode {
        sqlite3_wal_checkpoint_v2(db, nil, mode, nil, nil)
        sidecars = nil
      }
      sqlite3_close(db)
    }
    needsSecureCheckpoint = false
    (handle, identity, isReadOnly) = (nil, nil, false)
  }
  func noteSecureCheckpointResult(_ succeeded: Bool) {
    needsSecureCheckpoint = !succeeded
  }
  @discardableResult
  func retryPendingSecureCheckpoint(nonBlocking: Bool = false) -> Bool {
    guard needsSecureCheckpoint, let db = handle, !isReadOnly else {
      return !needsSecureCheckpoint
    }
    let succeeded = Self.checkpoint(
      db, nonBlocking: nonBlocking, restoreBusyTimeoutMs: busyTimeoutMs)
    if succeeded { needsSecureCheckpoint = false }
    return succeeded
  }
  /// Moves securely deleted pages out of the journal. Until it succeeds, the old content can
  /// remain readable in the WAL or in database pages the WAL has not overwritten.
  @discardableResult
  static func checkpoint(
    _ db: OpaquePointer, nonBlocking: Bool = false,
    restoreBusyTimeoutMs: Int32 = defaultBusyTimeoutMs
  ) -> Bool {
    if nonBlocking { sqlite3_busy_timeout(db, 0) }
    defer { if nonBlocking { sqlite3_busy_timeout(db, restoreBusyTimeoutMs) } }
    let code = sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil)
    if code != SQLITE_OK {
      Log.warn(
        "HISTORY", "Checkpoint incomplete (SQLite \(code)); deleted content may remain on disk.")
    }
    return code == SQLITE_OK
  }
  /// SQLite can create -wal and -shm after open, so writes look again until both are known.
  func captureSidecars() {
    guard handle != nil, sidecars?.isComplete != true, let identity,
      SQLiteFileIdentity(path: path) == identity
    else { return }
    let found = SQLiteFileSidecars(path: path)
    // Never adopt the journal of a database that replaced this one during the scan.
    if SQLiteFileIdentity(path: path) == identity { sidecars = found }
  }
  func clearSidecarsIfUnchanged() {
    if SQLiteFileIdentity(path: path) == identity { sidecars = nil }
  }
  func withCachedStatement<T>(
    _ db: OpaquePointer, _ sql: String, onPrepareError: (Int32) -> T,
    body: (OpaquePointer) -> T
  ) -> T {
    cached(db, sql, onPrepareError, body)
  }
  func withCachedStatement<T>(
    _ db: OpaquePointer, _ sql: String, error: Error,
    _ body: (OpaquePointer) throws -> T
  ) throws -> T {
    try cached(db, sql, { _ in throw error }, body)
  }
  private func cached<T>(
    _ db: OpaquePointer, _ sql: String, _ fail: (Int32) throws -> T,
    _ body: (OpaquePointer) throws -> T
  ) rethrows -> T {
    var stmt = statementCache[sql]
    if stmt == nil {
      let code = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
      guard code == SQLITE_OK else { return try fail(code) }
      statementCache[sql] = stmt
    }
    guard let stmt else { return try fail(SQLITE_OK) }
    defer {
      sqlite3_reset(stmt)
      sqlite3_clear_bindings(stmt)
    }
    return try body(stmt)
  }
  func run(_ db: OpaquePointer, _ sql: String, _ values: [SQLiteValue] = []) -> Int32 {
    func step(_ stmt: OpaquePointer) -> Int32 {
      Self.bindAll(stmt, values)
      return sqlite3_step(stmt)
    }
    let code = cached(db, sql, { $0 }, step)
    if code == SQLITE_DONE { captureSidecars() }
    return code
  }
  func execute(_ db: OpaquePointer, _ sql: String, _ args: [SQLiteValue]) throws {
    guard run(db, sql, args) == SQLITE_DONE else { throw HistoryRepositoryError.queryFailed }
  }
  func rows<T>(
    _ db: OpaquePointer, _ sql: String, _ values: [SQLiteValue] = [],
    _ row: (OpaquePointer) -> T
  ) throws -> [T] {
    var result: [T] = []
    try each(db, sql, values) { result.append(row($0)) }
    return result
  }
  func each(
    _ db: OpaquePointer, _ sql: String, _ values: [SQLiteValue], _ row: (OpaquePointer) -> Void
  ) throws {
    try withCachedStatement(db, sql, error: HistoryRepositoryError.queryFailed) {
      try Self.each($0, values, row)
    }
  }
  static func each(_ stmt: OpaquePointer, _ values: [SQLiteValue], _ row: (OpaquePointer) -> Void)
    throws
  {
    bindAll(stmt, values)
    var code = sqlite3_step(stmt)
    while code == SQLITE_ROW {
      row(stmt)
      code = sqlite3_step(stmt)
    }
    guard code == SQLITE_DONE else { throw HistoryRepositoryError.queryFailed }
  }
  static func exec(_ db: OpaquePointer, _ sql: String) throws {
    let code = sqlite3_exec(db, sql, nil, nil, nil)
    guard code == SQLITE_OK else {
      throw (code & 255) == SQLITE_READONLY
        ? HistoryRepositoryError.databaseUnavailable : HistoryRepositoryError.queryFailed
    }
  }
  @discardableResult
  static func transaction(_ db: OpaquePointer, secure: Bool = false, _ body: () throws -> Void)
    throws -> Bool
  {
    if secure { sqlite3_exec(db, "PRAGMA secure_delete=ON", nil, nil, nil) }
    try exec(db, "BEGIN IMMEDIATE")
    defer { if sqlite3_get_autocommit(db) == 0 { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) } }
    try body()
    try exec(db, "COMMIT")
    return secure ? checkpoint(db) : true
  }
  static func withRetry(_ attempt: () -> Int32) -> Bool {
    for delay: UInt32 in [0, 50_000, 200_000] {
      if delay > 0 { usleep(delay) }
      let code = attempt()
      if code == SQLITE_DONE { return true }
      guard code == SQLITE_BUSY || code == SQLITE_LOCKED else { return false }
    }
    return false
  }
  static func isReadOnlyError(_ db: OpaquePointer) -> Bool {
    (sqlite3_errcode(db) & 0xFF) == SQLITE_READONLY
  }
  static func lastError(_ db: OpaquePointer) -> String { String(cString: sqlite3_errmsg(db)) }
  static func bind(_ stmt: OpaquePointer, _ index: Int32, _ value: SQLiteValue) {
    value.bind(to: stmt, index: index)
  }
  static func bindAll(_ stmt: OpaquePointer, _ values: [SQLiteValue]) {
    for (offset, value) in values.enumerated() {
      value.bind(to: stmt, index: Int32(offset + 1))
    }
  }
  static func text(_ stmt: OpaquePointer, _ index: Int32) -> String {
    guard let bytes = sqlite3_column_text(stmt, index) else { return "" }
    return String(
      decoding: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(stmt, index))),
      as: UTF8.self)
  }
  static func optionalText(_ stmt: OpaquePointer, _ index: Int32) -> String? {
    sqlite3_column_type(stmt, index) == SQLITE_NULL ? nil : text(stmt, index)
  }
  static func double(_ stmt: OpaquePointer, _ index: Int32) -> Double? {
    sqlite3_column_type(stmt, index) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, index)
  }
  static func int(_ stmt: OpaquePointer, _ index: Int32) -> Int? {
    sqlite3_column_type(stmt, index) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, index))
  }
  static func int64(_ stmt: OpaquePointer, _ index: Int32) -> Int64? {
    sqlite3_column_type(stmt, index) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, index)
  }
  static func percentile(_ sorted: [Double], _ quantile: Double) -> Double? {
    guard !sorted.isEmpty else { return nil }
    let position = Double(sorted.count - 1) * quantile
    let lower = Int(position)
    let upper = min(sorted.count - 1, Int(position.rounded(.up)))
    return sorted[lower] + (sorted[upper] - sorted[lower]) * (position - Double(lower))
  }
}
