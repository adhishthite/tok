// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation
import Observation
import TokEngine

@MainActor
@Observable
final class HistoryViewStore {
  var search = "" { didSet { reload(debounceSearch: true, resetLimit: true) } }
  var days = 7 { didSet { reload(resetLimit: true) } }
  var selection: Set<Int64> = []
  private(set) var entries: [HistoryEntry] = []
  private(set) var statistics = HistoryStatistics.empty
  private(set) var loading = false
  private(set) var error: String?
  var visible = false
  static let pageSize = 500
  private(set) var limit = pageSize
  private(set) var totalCount = 0
  @ObservationIgnored private var repository = HistoryRepository(path: "")
  @ObservationIgnored private var queryTask: Task<Void, Never>?

  func configure(path: String) {
    repository = HistoryRepository(path: path)
    if visible { reload() }
  }

  var canShowMore: Bool { totalCount > entries.count && limit < HistoryRepository.maxRows }

  func showMore() {
    limit += Self.pageSize
    reload()
  }

  private var since: Date {
    switch days {
    case 0: Date(timeIntervalSince1970: 0)
    case 1: Calendar.current.startOfDay(for: Date())
    default: Calendar.current.date(byAdding: .day, value: -days, to: Date())!
    }
  }

  func reload(debounceSearch: Bool = false, resetLimit: Bool = false) {
    guard visible else { return }
    if resetLimit { limit = Self.pageSize }
    queryTask?.cancel()
    loading = true
    queryTask = Task { [weak self] in
      do {
        if debounceSearch { try await Task.sleep(for: .milliseconds(180)) }
        try Task.checkCancellation()
        guard let self else { return }
        let (repository, search, since) = (self.repository, self.search, self.since)
        async let rows = repository.entries(search: search, since: since, limit: self.limit)
        async let stats = repository.statistics(since: since)
        async let total = repository.count(search: search, since: since)
        let result = try await (rows, stats, total)
        guard !Task.isCancelled else { return }
        (self.entries, self.statistics, self.totalCount) = result
        self.selection.formIntersection(result.0.map(\.id))
        (self.error, self.loading) = (nil, false)
      } catch is CancellationError {} catch {
        guard !Task.isCancelled, let self else { return }
        (self.error, self.loading) = (error.localizedDescription, false)
      }
    }
  }

  func deleteSelection() async {
    let ids = selection
    await change { try await $0.delete(ids: ids) }
  }
  func clear() async { await change { try await $0.clear() } }

  private func change(_ operation: (HistoryRepository) async throws -> Void) async {
    do {
      try await operation(repository)
      selection = []
      reload()
    } catch { self.error = error.localizedDescription }
  }

  var selectedText: String {
    entries.filter { selection.contains($0.id) }.map(\.text).joined(separator: "\n\n")
  }
  func copySelection() { if !selectedText.isEmpty { FileDialogs.copy(selectedText) } }

  func exportCSV() async {
    guard
      let url = FileDialogs.save(
        as: "Tok history.csv",
        message: "Exports all history. Spreadsheet formula prefixes in text are escaped.")
    else { return }
    do {
      let all = try await repository.entries(limit: 0)
      try await Task.detached(priority: .utility) {
        let lines = [Self.csvHeader] + all.map(Self.csvRow)
        try (lines.joined(separator: "\r\n") + "\r\n").write(
          to: url, atomically: true, encoding: .utf8)
      }.value
    } catch { self.error = "Could not export history. Check the destination and try again." }
  }

  nonisolated private static let csvHeader =
    "Date,Text,Application,Route,Status,Words,Cost USD,Total ms,Cleanup status,Cleanup model,Cleanup ms,Cleanup input tokens,Cleanup output tokens,Cleanup thinking tokens,Cleanup cost USD,Cleanup error,Cleanup app context,Transcription cost USD"

  nonisolated private static func csvRow(_ row: HistoryEntry) -> String {
    func text<Value>(_ value: Value?) -> String { value.map { "\($0)" } ?? "" }
    let cleanup = row.postProcessing
    return [
      row.date.ISO8601Format(), row.text, row.app, row.route, row.outcome, text(row.words),
      text(row.cost), text(row.totalMs), text(cleanup?.status), text(cleanup?.model),
      text(cleanup?.latencyMs), text(cleanup?.inputTokens), text(cleanup?.outputTokens),
      text(cleanup?.thinkingTokens), text(cleanup?.costUSD), text(cleanup?.errorCode),
      text(cleanup?.appContextUsed), text(row.transcriptionCost),
    ].map(CSVField.encode).joined(separator: ",")
  }
}

/// Stats dashboard state and writer. Records settled turns whether or not history is on.
@MainActor
@Observable
final class StatsViewStore {
  var range = StatsRange.week { didSet { reload() } }
  private(set) var report = StatsReport.empty(.week)
  private(set) var loading = false
  private(set) var error: String?
  private(set) var wordsToday = 0
  var visible = false
  @ObservationIgnored private(set) var repository: StatsRepository?
  private(set) var isEnabled = true
  private var trackWords = true
  @ObservationIgnored private var typingWordsPerMinute = 40
  @ObservationIgnored private var reloadTask: Task<Void, Never>?
  @ObservationIgnored private var glanceTask: Task<Void, Never>?
  @ObservationIgnored private var glanceDay: Date?
  @ObservationIgnored private var glanceGeneration = 0
  @ObservationIgnored private let now: () -> Date
  @ObservationIgnored private let calendar: Calendar

  init(now: @escaping () -> Date = Date.init, calendar: Calendar = .autoupdatingCurrent) {
    self.now = now
    self.calendar = calendar
  }

  func refresh() {
    refreshGlance()
    reload()
  }

  private var today: Date { calendar.startOfDay(for: now()) }
  var fileURL: URL? { repository?.url }
  var tracksWords: Bool { isEnabled && trackWords }

  func configure(directory: URL, enabled: Bool, trackWords: Bool, typingWordsPerMinute: Int) {
    let url = directory.appendingPathComponent(StatsRepository.fileName)
    let changed =
      repository?.url != url || isEnabled != enabled || self.trackWords != trackWords
      || self.typingWordsPerMinute != typingWordsPerMinute
    if repository?.url != url {
      reloadTask?.cancel()
      glanceGeneration += 1
      (loading, glanceDay, wordsToday) = (false, nil, 0)
      repository = StatsRepository(directory: directory, calendar: calendar)
    }
    isEnabled = enabled
    self.trackWords = trackWords
    self.typingWordsPerMinute = typingWordsPerMinute
    if changed { reload() }
  }

  func record(_ turn: TurnRecord) {
    guard isEnabled, let repository else { return }
    let (trackWords, date) = (self.trackWords, now())
    enqueueGlance { store in
      do {
        let words = try await repository.record(turn, trackWords: trackWords, date: date)
        guard store.repository === repository else { return }
        let today = store.today
        if store.glanceDay != today {
          await store.loadGlance(repository, day: today)
        } else if store.calendar.startOfDay(for: date) == today {
          store.wordsToday += words
        }
        store.reload()
      } catch {
        if store.repository === repository { store.error = error.localizedDescription }
      }
    }
  }

  func reload() {
    guard visible, let repository else { return }
    reloadTask?.cancel()
    loading = true
    let (range, typingWordsPerMinute, now) = (self.range, self.typingWordsPerMinute, self.now())
    reloadTask = Task { [weak self] in
      do {
        let report = try await repository.report(
          range: range, typingWordsPerMinute: typingWordsPerMinute, now: now)
        guard !Task.isCancelled, let self else { return }
        (self.report, self.error, self.loading) = (report, nil, false)
      } catch is CancellationError {} catch {
        guard !Task.isCancelled, let self else { return }
        (self.error, self.loading) = (error.localizedDescription, false)
      }
    }
  }

  func refreshGlance() {
    guard let repository else { return }
    enqueueGlance { store in
      guard store.repository === repository else { return }
      await store.loadGlance(repository, day: store.today)
    }
  }

  func clear() async {
    guard let repository else { return }
    reloadTask?.cancel()
    let task = enqueueGlance { store in
      do {
        try await repository.clear()
        guard store.repository === repository else { return }
        (store.loading, store.wordsToday, store.glanceDay) = (false, 0, store.today)
        store.report = StatsReport.empty(
          store.range, typingWordsPerMinute: store.typingWordsPerMinute)
        store.reload()
      } catch {
        guard store.repository === repository else { return }
        (store.loading, store.error) = (false, error.localizedDescription)
      }
    }
    await task.value
  }

  /// Serializes refreshes, writes, and clears so a refresh cannot race with an increment.
  @discardableResult
  private func enqueueGlance(_ operation: @escaping @MainActor (StatsViewStore) async -> Void)
    -> Task<Void, Never>
  {
    let previous = glanceTask
    let task = Task { [weak self] in
      await previous?.value
      guard let self else { return }
      await operation(self)
    }
    glanceTask = task
    return task
  }

  private func loadGlance(_ repository: StatsRepository, day: Date) async {
    if glanceDay != day { (wordsToday, glanceDay) = (0, nil) }
    let generation = glanceGeneration
    guard let words = try? await repository.words(since: day), glanceGeneration == generation,
      day == today
    else { return }
    (glanceDay, wordsToday) = (day, words)
  }
}
