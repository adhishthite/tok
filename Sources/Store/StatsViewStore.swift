// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation
import Observation
import TokEngine

/// The stats dashboard's state and the app-side writer for the stats stream. Every
/// settled turn is recorded here whether or not history is on.
@MainActor
@Observable
final class StatsViewStore {
  var range = StatsRange.week { didSet { reload() } }
  private(set) var report = StatsReport.empty(.week)
  private(set) var loading = false
  private(set) var error: String?
  /// Words dictated today, for the menu-bar glance.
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

  /// Refresh local data on demand, on activation, and when the calendar day changes.
  func refresh() {
    refreshGlance()
    reload()
  }

  var fileURL: URL? { repository?.url }
  var tracksWords: Bool { isEnabled && trackWords }

  func configure(directory: URL, enabled: Bool, trackWords: Bool, typingWordsPerMinute: Int) {
    let url = directory.appendingPathComponent(StatsRepository.fileName)
    let changed =
      repository?.url != url || isEnabled != enabled || self.trackWords != trackWords
      || self.typingWordsPerMinute != typingWordsPerMinute
    if repository?.url != url {
      reloadTask?.cancel()
      loading = false
      glanceGeneration += 1
      glanceDay = nil
      wordsToday = 0
      repository = StatsRepository(directory: directory, calendar: calendar)
    }
    isEnabled = enabled
    self.trackWords = trackWords
    self.typingWordsPerMinute = typingWordsPerMinute
    if changed { reload() }
  }

  /// Fire-and-forget from the turn-settled path. The write happens on the repository queue.
  func record(_ turn: TurnRecord) {
    guard isEnabled, let repository else { return }
    let trackWords = self.trackWords
    let date = now()
    enqueueGlance { store in
      do {
        let words = try await repository.record(turn, trackWords: trackWords, date: date)
        guard store.repository === repository else { return }
        let today = store.calendar.startOfDay(for: store.now())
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
    let range = self.range
    let typingWordsPerMinute = self.typingWordsPerMinute
    let now = self.now()
    reloadTask = Task { [weak self] in
      do {
        let report = try await repository.report(
          range: range, typingWordsPerMinute: typingWordsPerMinute, now: now)
        guard !Task.isCancelled, let self else { return }
        self.report = report
        self.error = nil
        self.loading = false
      } catch is CancellationError {
      } catch {
        guard !Task.isCancelled else { return }
        self?.error = error.localizedDescription
        self?.loading = false
      }
    }
  }

  func refreshGlance() {
    guard let repository else { return }
    enqueueGlance { store in
      guard store.repository === repository else { return }
      await store.loadGlance(repository, day: store.calendar.startOfDay(for: store.now()))
    }
  }

  func clear() async {
    guard let repository else { return }
    reloadTask?.cancel()
    let task = enqueueGlance { store in
      do {
        try await repository.clear()
        guard store.repository === repository else { return }
        store.loading = false
        store.wordsToday = 0
        store.glanceDay = store.calendar.startOfDay(for: store.now())
        store.report = StatsReport.empty(
          store.range, typingWordsPerMinute: store.typingWordsPerMinute)
        store.reload()
      } catch {
        guard store.repository === repository else { return }
        store.loading = false
        store.error = error.localizedDescription
      }
    }
    await task.value
  }

  /// Orders refreshes, writes and clears so a refresh cannot count a turn that
  /// will later increment the same total on completion.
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
    if glanceDay != day {
      wordsToday = 0
      glanceDay = nil
    }
    let generation = glanceGeneration
    guard let words = try? await repository.words(since: day), glanceGeneration == generation,
      day == calendar.startOfDay(for: now())
    else { return }
    glanceDay = day
    wordsToday = words
  }
}
