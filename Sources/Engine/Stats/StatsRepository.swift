// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation
import SQLite3

/// Pure aggregation over rows the stats repository read.
enum StatsCalculator {
  struct Input {
    var (range, turns, previousWords): (StatsRange, [StatsTurn], Int?)
    var successDays: [String]
    var topWords: [StatsWordCount] = []
    var rareWords: [StatsWordCount] = []
    var distinctWords = 0
    var typingWordsPerMinute: Int
    var (now, calendar): (Date, Calendar)
  }
  static let seriesLimit = 400
  static func report(_ input: Input) -> StatsReport {
    let calendar = input.calendar
    let successes = input.turns.filter(\.success)
    let first = input.turns.first?.date
    let daysSinceFirst =
      first.flatMap { calendar.dateComponents([.day], from: $0, to: input.now).day } ?? 0
    var report = StatsReport(
      range: input.range, bucket: .forRange(input.range, spanDays: daysSinceFirst),
      typingWordsPerMinute: input.typingWordsPerMinute)
    (report.attempts, report.dictations) = (input.turns.count, successes.count)
    (report.previousWords, report.firstDate) = (input.previousWords, first)
    (report.topWords, report.rareWords) = (input.topWords, input.rareWords)
    report.distinctWords = input.distinctWords
    var latencies: [Double] = []
    var apps: [String: StatsAppShare] = [:]
    var days = Set<String>()
    for turn in successes {
      if let ms = turn.totalMs, ms.isFinite { latencies.append(ms) }
      report.words += turn.words
      report.characters += turn.characters
      report.speakingSeconds += turn.audioSeconds ?? 0
      report.latencySeconds += (turn.totalMs ?? 0) / 1000
      report.longestWords = max(report.longestWords, turn.words)
      report.hours[calendar.component(.hour, from: turn.date)] += turn.words
      let name = turn.app.isEmpty ? "Unknown" : turn.app
      apps[name, default: .init(name: name, words: 0, dictations: 0)].words += turn.words
      apps[name]?.dictations += 1
      days.insert(dayKey(for: turn.date, calendar: calendar))
    }
    latencies.sort()
    report.medianLatencyMs = percentile(latencies, 0.5)
    report.activeDays = days.count
    report.apps = Array(apps.values.sorted { ($0.words, $0.name) > ($1.words, $1.name) }.prefix(8))
    report.series = series(
      successes, range: input.range, bucket: report.bucket, now: input.now, calendar: calendar)
    (report.currentStreakDays, report.bestStreakDays) = streaks(
      successDays: input.successDays, now: input.now, calendar: calendar)
    return report
  }
  /// One point per bucket across the whole window, zeros included.
  static func series(
    _ turns: [StatsTurn], range: StatsRange, bucket: StatsBucket, now: Date, calendar: Calendar
  ) -> [StatsSeriesPoint] {
    let window = range.interval(now: now, calendar: calendar)
    func key(_ date: Date) -> Date? {
      calendar.dateInterval(of: bucket.component, for: date)?.start
    }
    let start = window?.start ?? turns.first?.date ?? now
    guard var cursor = key(start), let end = key(max(start, window.map { $0.end - 1 } ?? now))
    else { return [] }
    func empty(_ date: Date) -> StatsSeriesPoint {
      .init(date: date, words: 0, dictations: 0, speakingSeconds: 0)
    }
    var totals = [Date: StatsSeriesPoint]()
    for turn in turns {
      guard let date = key(turn.date) else { continue }
      var point = totals[date] ?? empty(date)
      point.words += turn.words
      point.dictations += 1
      point.speakingSeconds += turn.audioSeconds ?? 0
      totals[date] = point
    }
    var points: [StatsSeriesPoint] = []
    while cursor <= end, points.count < seriesLimit {
      points.append(totals[cursor] ?? empty(cursor))
      guard let next = calendar.date(byAdding: bucket.component, value: 1, to: cursor) else {
        break
      }
      cursor = next
    }
    return points
  }
  /// Counts back from today, or yesterday when today has no dictation yet.
  static func streaks(successDays: [String], now: Date, calendar: Calendar) -> (
    current: Int, best: Int
  ) {
    let days = Set(successDays.compactMap { date(fromDayKey: $0, calendar: calendar) })
    guard !days.isEmpty else { return (0, 0) }
    let today = calendar.startOfDay(for: now)
    var cursor = days.contains(today) ? today : calendar.date(byAdding: .day, value: -1, to: today)!
    var current = 0
    while days.contains(cursor) {
      current += 1
      cursor = calendar.date(byAdding: .day, value: -1, to: cursor)!
    }
    var (best, run) = (0, 0)
    var previous: Date?
    for day in days.sorted() {
      let gap = previous.flatMap { calendar.dateComponents([.day], from: $0, to: day).day }
      run = gap == 1 ? run + 1 : 1
      best = max(best, run)
      previous = day
    }
    return (current, best)
  }
  static func dayKey(for date: Date, calendar: Calendar) -> String {
    let parts = calendar.dateComponents([.year, .month, .day], from: date)
    return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
  }
  static func date(fromDayKey key: String, calendar: Calendar) -> Date? {
    let parts = key.split(separator: "-").compactMap { Int($0) }
    guard parts.count == 3 else { return nil }
    return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
  }
  static func percentile(_ sorted: [Double], _ quantile: Double) -> Double? {
    SQLiteConnection.percentile(sorted, quantile)
  }
}

/// Local dictation stats: counts, timing, and per-day word frequencies. Transcripts are
/// never written here. The serial queue owns the connection.
public final class StatsRepository: @unchecked Sendable {
  public static let fileName = "stats.db"
  public static let wordListLimit = 25
  public let url: URL
  private let queue = DispatchQueue(label: "com.adhishthite.tok.stats", qos: .utility)
  private let calendar: Calendar
  private let connection: SQLiteConnection
  private static let schema = """
    CREATE TABLE IF NOT EXISTS dictations (
      id INTEGER PRIMARY KEY AUTOINCREMENT, ts_epoch REAL NOT NULL, day TEXT NOT NULL,
      outcome TEXT NOT NULL, words INTEGER NOT NULL DEFAULT 0, chars INTEGER NOT NULL DEFAULT 0,
      audio_seconds REAL, total_ms REAL, app_name TEXT);
    CREATE INDEX IF NOT EXISTS idx_dictations_ts ON dictations(ts_epoch);
    CREATE TABLE IF NOT EXISTS word_days (
      day TEXT NOT NULL, word TEXT NOT NULL, count INTEGER NOT NULL DEFAULT 0,
      PRIMARY KEY (day, word)) WITHOUT ROWID;
    """
  public init(directory: URL, calendar: Calendar = .current) {
    self.url = directory.appendingPathComponent(Self.fileName)
    self.calendar = calendar
    self.connection = SQLiteConnection(path: url.path)
  }
  @discardableResult
  public func record(_ turn: TurnRecord, trackWords: Bool, date: Date = Date()) async throws -> Int
  {
    let day = StatsCalculator.dayKey(for: date, calendar: calendar)
    return try await withDatabase(create: true) { db in
      guard let db else { throw StatsRepositoryError.databaseUnavailable }
      let tokens = WordTokenizer.words(in: turn.text ?? "")
      let success = turn.outcome == "success"
      let words = trackWords && success ? tokens.compactMap(StatsWordTokenizer.normalize) : []
      let counts = words.reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }
      try SQLiteConnection.transaction(db) {
        let insert =
          "INSERT INTO dictations (ts_epoch,day,outcome,words,chars,audio_seconds,total_ms,app_name) VALUES (?,?,?,?,?,?,?,?)"
        try self.connection.execute(
          db, insert,
          [
            .double(date.timeIntervalSince1970), .text(day), .text(turn.outcome),
            .int(tokens.count),
            .int(turn.charCount), .double(turn.audioSeconds), .double(turn.totalMs),
            .text(turn.appName),
          ])
        let upsert =
          "INSERT INTO word_days (day,word,count) VALUES (?,?,?) ON CONFLICT(day,word) DO UPDATE SET count=count+excluded.count"
        for (word, count) in counts {
          try self.connection.execute(db, upsert, [.text(day), .text(word), .int(count)])
        }
      }
      return success ? tokens.count : 0
    }
  }
  public func report(range: StatsRange, typingWordsPerMinute: Int, now: Date = Date()) async throws
    -> StatsReport
  {
    try await withDatabase(create: false) { [self] db in
      guard let db else { return .empty(range, typingWordsPerMinute: typingWordsPerMinute) }
      let window = range.interval(now: now, calendar: calendar)
      let since = window?.start.timeIntervalSince1970 ?? 0
      let day = window.map { StatsCalculator.dayKey(for: $0.start, calendar: calendar) } ?? ""
      let sql =
        "SELECT ts_epoch,outcome,words,chars,audio_seconds,total_ms,app_name FROM dictations WHERE ts_epoch >= ? ORDER BY ts_epoch,id"
      let turns = try connection.rows(db, sql, [.double(since)]) {
        StatsTurn(
          date: Date(timeIntervalSince1970: sqlite3_column_double($0, 0)),
          success: SQLiteConnection.text($0, 1) == "success",
          words: Int(sqlite3_column_int64($0, 2)),
          characters: Int(sqlite3_column_int64($0, 3)),
          audioSeconds: SQLiteConnection.double($0, 4),
          totalMs: SQLiteConnection.double($0, 5), app: SQLiteConnection.text($0, 6))
      }
      let days = try connection.rows(
        db, "SELECT DISTINCT day FROM dictations WHERE outcome='success'"
      ) { SQLiteConnection.text($0, 0) }
      let previous = try range.previousComparisonInterval(now: now, calendar: calendar).map {
        try words(db, since: $0.start, before: $0.end)
      }
      func ranked(_ order: String) throws -> [StatsWordCount] {
        let sql =
          "SELECT word,SUM(count) AS n FROM word_days WHERE day >= ? GROUP BY word ORDER BY n \(order),word ASC LIMIT ?"
        return try connection.rows(db, sql, [.text(day), .int(Self.wordListLimit)]) {
          .init(word: SQLiteConnection.text($0, 0), count: Int(sqlite3_column_int64($0, 1)))
        }
      }
      let distinct = try scalar(
        db, "SELECT COUNT(DISTINCT word) FROM word_days WHERE day >= ?", [.text(day)])
      return try StatsCalculator.report(
        .init(
          range: range, turns: turns, previousWords: previous, successDays: days,
          topWords: ranked("DESC"), rareWords: ranked("ASC"), distinctWords: distinct,
          typingWordsPerMinute: typingWordsPerMinute, now: now, calendar: calendar))
    }
  }
  public func words(since: Date) async throws -> Int {
    try await withDatabase(create: false) { db in
      guard let db else { return 0 }
      return try self.words(db, since: since, before: nil)
    }
  }
  public func clear() async throws {
    try await withDatabase(create: false) { db in
      guard let db else { return }
      try SQLiteConnection.transaction(db, secure: true) {
        try SQLiteConnection.exec(db, "DELETE FROM dictations; DELETE FROM word_days;")
      }
      self.connection.captureSidecars()
    }
  }
  private func scalar(_ db: OpaquePointer, _ sql: String, _ args: [SQLiteValue]) throws -> Int {
    try connection.rows(db, sql, args) { Int(sqlite3_column_int64($0, 0)) }.first ?? 0
  }
  private func words(_ db: OpaquePointer, since: Date, before: Date?) throws -> Int {
    let sql =
      "SELECT SUM(words) FROM dictations WHERE outcome='success' AND ts_epoch >= ? AND ts_epoch < ?"
    return try scalar(
      db, sql,
      [
        .double(since.timeIntervalSince1970),
        .double(before?.timeIntervalSince1970 ?? .greatestFiniteMagnitude),
      ])
  }
  private func withDatabase<T: Sendable>(
    create: Bool, _ body: @escaping @Sendable (OpaquePointer?) throws -> T
  ) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
      queue.async {
        continuation.resume(
          with: Result {
            do {
              let db = try self.connection.open(create: create, readOnlyAllowed: false) {
                try SQLiteConnection.exec($0, Self.schema)
              }
              return try body(db)
            } catch is SQLiteOpenError {
              throw StatsRepositoryError.databaseUnavailable
            } catch is HistoryRepositoryError { throw StatsRepositoryError.queryFailed }
          })
      }
    }
  }
}
