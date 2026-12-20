// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

public enum StatsRepositoryError: LocalizedError {
  case databaseUnavailable
  case queryFailed
  public var errorDescription: String? {
    switch self {
    case .databaseUnavailable: "Could not open the stats database."
    case .queryFailed: "Could not read or update the stats database."
    }
  }
}

public struct StatsAppShare: Sendable, Equatable, Identifiable {
  public var (name, words, dictations): (String, Int, Int)
  public var id: String { name }
  public init(name: String, words: Int, dictations: Int) {
    (self.name, self.words, self.dictations) = (name, words, dictations)
  }
}

public enum StatsBucket: Sendable, Equatable {
  case hour
  case day
  case month
  public var component: Calendar.Component {
    switch self {
    case .hour: .hour
    case .day: .day
    case .month: .month
    }
  }
  static func forRange(_ range: StatsRange, spanDays: Int) -> StatsBucket {
    switch range {
    case .today: .hour
    case .week, .month: .day
    case .year: .month
    case .all: spanDays <= 92 ? .day : .month
    }
  }
}

public enum StatsRange: String, CaseIterable, Identifiable, Sendable {
  case today
  case week
  case month
  case year
  case all
  public var id: String { rawValue }
  public var title: String {
    switch self {
    case .today: "Today"
    case .all: "All time"
    default: "This \(rawValue)"
    }
  }
  public var previousTitle: String? {
    guard self != .all else { return nil }
    let period = self == .today ? "yesterday" : "last \(rawValue)"
    return "the same elapsed time \(period)"
  }
  private var component: Calendar.Component? {
    switch self {
    case .today: .day
    case .week: .weekOfYear
    case .month: .month
    case .year: .year
    case .all: nil
    }
  }
  public func interval(now: Date, calendar: Calendar) -> DateInterval? {
    guard let component else { return nil }
    return calendar.dateInterval(of: component, for: now)
  }
  public func previousComparisonInterval(now: Date, calendar: Calendar) -> DateInterval? {
    guard let current = interval(now: now, calendar: calendar),
      let start = previousStart(now: now, calendar: calendar)
    else { return nil }
    let elapsed = now.timeIntervalSince(current.start)
    guard elapsed > 0, elapsed <= current.start.timeIntervalSince(start) else { return nil }
    return DateInterval(start: start, duration: elapsed)
  }
  public func previousStart(now: Date, calendar: Calendar) -> Date? {
    guard let component, let interval = interval(now: now, calendar: calendar) else { return nil }
    return calendar.date(byAdding: component, value: -1, to: interval.start)
  }
}

public struct StatsSeriesPoint: Sendable, Equatable, Identifiable {
  public var date: Date
  public var words: Int
  public var dictations: Int
  public var speakingSeconds: Double
  public var id: Date { date }
  public var wordsPerMinute: Double? {
    speakingSeconds > 0 && words > 0 ? Double(words) / (speakingSeconds / 60) : nil
  }
  public init(date: Date, words: Int, dictations: Int, speakingSeconds: Double) {
    self.date = date
    self.words = words
    self.dictations = dictations
    self.speakingSeconds = speakingSeconds
  }
}

struct StatsTurn: Sendable, Equatable {
  var (date, success, words): (Date, Bool, Int)
  var (characters, audioSeconds, totalMs): (Int, Double?, Double?)
  var app: String
}

public struct StatsWordCount: Sendable, Equatable, Identifiable {
  public var word: String
  public var count: Int
  public var id: String { word }
  public init(word: String, count: Int) {
    self.word = word
    self.count = count
  }
}

public struct StatsReport: Sendable, Equatable {
  public var (range, bucket, typingWordsPerMinute): (StatsRange, StatsBucket, Int)
  public var words = 0
  public var previousWords: Int? = nil
  public var (dictations, attempts, characters) = (0, 0, 0)
  public var (speakingSeconds, latencySeconds) = (0.0, 0.0)
  public var longestWords = 0
  public var medianLatencyMs: Double? = nil
  public var (activeDays, currentStreakDays, bestStreakDays) = (0, 0, 0)
  public var firstDate: Date? = nil
  public var series: [StatsSeriesPoint] = []
  public var hours = [Int](repeating: 0, count: 24)
  public var apps: [StatsAppShare] = []
  public var topWords: [StatsWordCount] = []
  public var rareWords: [StatsWordCount] = []
  public var distinctWords = 0
  public init(range: StatsRange, bucket: StatsBucket, typingWordsPerMinute: Int) {
    (self.range, self.bucket, self.typingWordsPerMinute) = (range, bucket, typingWordsPerMinute)
  }
  public static func empty(_ range: StatsRange, typingWordsPerMinute: Int = 40) -> StatsReport {
    StatsReport(
      range: range, bucket: StatsBucket.forRange(range, spanDays: 0),
      typingWordsPerMinute: typingWordsPerMinute)
  }
  public var wordsPerMinute: Double? {
    speakingSeconds > 0 && words > 0 ? Double(words) / (speakingSeconds / 60) : nil
  }
  public var typingSeconds: Double {
    Double(words) / Double(max(1, typingWordsPerMinute)) * 60
  }
  public var spentSeconds: Double { speakingSeconds + latencySeconds }
  public var savedSeconds: Double { max(0, typingSeconds - spentSeconds) }
  public var averageWords: Double? { dictations > 0 ? Double(words) / Double(dictations) : nil }
  public var wordsChange: Double? {
    guard let previousWords, previousWords > 0 else { return nil }
    return Double(words - previousWords) / Double(previousWords)
  }
}
