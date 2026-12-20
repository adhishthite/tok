// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AppKit
import Combine
import SwiftUI
import TokEngine

/// Rounded surface for one dashboard section.
struct StatsCard<Content: View>: View {
  var title: String? = nil
  var subtitle: String? = nil
  @ViewBuilder let content: Content

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      if let title {
        VStack(alignment: .leading, spacing: 2) {
          Text(title).font(.headline)
          if let subtitle { Text(subtitle).secondary() }
        }
      }
      content
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(16)
    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.quaternary))
  }
}

/// Headline metric tile with caption and optional trend indicator.
struct StatsTile: View {
  let title: String
  let value: String
  var detail: String? = nil
  var rising: Bool? = nil

  var body: some View {
    StatsCard {
      VStack(alignment: .leading, spacing: 6) {
        Text(title).secondary()
        Text(value)
          .font(.system(.title, design: .rounded).weight(.semibold)).monospacedDigit()
          .contentTransition(.numericText())
          .lineLimit(1).minimumScaleFactor(0.7)
        if let detail {
          HStack(spacing: 4) {
            if let rising {
              Image(systemName: rising ? "arrow.up.right" : "arrow.down.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(rising ? Color.green : Color.secondary)
                .accessibilityHidden(true)
            }
            Text(detail).secondary()
          }
          .lineLimit(2).fixedSize(horizontal: false, vertical: true)
        }
      }
    }
    .accessibilityElement(children: .combine)
  }
}

/// Inline editor for `TYPING_WPM`, which drives the time-saved estimate.
struct StatsTypingSpeedRow: View {
  @Environment(DictationStore.self) private var store
  private static let key = "TYPING_WPM"
  private static let range = 10...200

  var body: some View {
    HStack(spacing: 8) {
      Text("Time saved assumes you type at").foregroundStyle(.secondary)
      TextField("Typing speed", value: binding, format: .number.grouping(.never))
        .labelsHidden().textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing)
        .frame(width: 52)
      Stepper("Typing speed", value: binding, in: Self.range, step: 5).labelsHidden()
      Text("words per minute.").foregroundStyle(.secondary)
      if store.settings.isOverridden(Self.key) {
        Label("Set by environment", systemImage: "terminal").foregroundStyle(.secondary)
      }
    }
    .font(.callout)
    .disabled(store.settings.isOverridden(Self.key))
  }

  private var binding: Binding<Int> {
    Binding(
      get: { Int(store.settings.string(Self.key)) ?? 40 },
      set: {
        store.settings.set(
          Self.key, String(min(max($0, Self.range.lowerBound), Self.range.upperBound)))
      })
  }
}

struct StatsView: View {
  @Environment(DictationStore.self) private var store
  @State private var confirmReset = false
  private let columns = Array(repeating: GridItem(.flexible(), spacing: 12), count: 3)

  var body: some View {
    @Bindable var stats = store.stats
    let report = stats.report
    ScrollView {
      VStack(alignment: .leading, spacing: 16) {
        LazyVGrid(columns: columns, spacing: 12) { tiles(report) }
        StatsTypingSpeedRow()
        if report.attempts == 0 && !stats.loading {
          emptyState(report)
        } else {
          StatsCard(title: "Words dictated", subtitle: seriesSubtitle(report)) {
            StatsActivityChart(points: report.series, bucket: report.bucket, range: report.range)
          }
          HStack(alignment: .top, spacing: 16) {
            StatsCard(title: "By application", subtitle: "Where your words went") {
              if report.apps.isEmpty {
                note("No applications recorded yet.")
              } else {
                StatsAppsChart(apps: report.apps)
              }
            }
            StatsCard(title: "Time of day", subtitle: "Words by hour") {
              StatsHourChart(hours: report.hours)
            }
          }
          wordsSection(report)
          StatsCard(title: "Details") { details(report) }
        }
        if let error = stats.error { Text(error).font(.callout).foregroundStyle(.red) }
      }
      .padding(20)
    }
    .background(Color(nsColor: .windowBackgroundColor))
    .safeAreaInset(edge: .top, spacing: 0) { if !stats.isEnabled { trackingOffBanner } }
    .toolbar {
      ToolbarItem {
        Picker("Range", selection: $stats.range) {
          ForEach(StatsRange.allCases) { range in Text(range.title).tag(range) }
        }.pickerStyle(.segmented).frame(width: 440)
      }
      ToolbarItem {
        Button("Refresh", systemImage: "arrow.clockwise") { stats.refresh() }
          .keyboardShortcut("r")
          .help("Refresh stats from this Mac (Command-R)")
          .disabled(stats.loading)
      }
      ToolbarItem {
        Menu {
          Button("Show stats file") { if let url = stats.fileURL { FileDialogs.reveal(url) } }
          Divider()
          Button("Reset stats…", role: .destructive) { confirmReset = true }
        } label: {
          Label("Stats actions", systemImage: "ellipsis.circle")
        }
      }
    }
    .frame(minWidth: 840, minHeight: 600)
    .task {
      stats.visible = true
      stats.refresh()
    }
    .onDisappear { stats.visible = false }
    .onReceive(Self.refreshSignals) { _ in stats.refresh() }
    .resetStatsDialog(isPresented: $confirmReset, stats: stats)
  }

  private static let refreshSignals = Publishers.Merge3(
    NotificationCenter.default.publisher(for: .NSCalendarDayChanged),
    NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification),
    NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification))

  @ViewBuilder private func tiles(_ report: StatsReport) -> some View {
    StatsTile(
      title: "Words", value: StatsFormat.count(report.words),
      detail: StatsFormat.change(report.wordsChange, against: report.range.previousTitle)
        ?? sinceDetail(report),
      rising: report.wordsChange.flatMap { $0 == 0 ? nil : $0 > 0 })
    StatsTile(
      title: "Time saved", value: StatsFormat.duration(report.savedSeconds),
      detail: report.words == 0
        ? "Compared with typing the same words."
        : "Typing \(StatsFormat.count(report.words)) words takes about \(StatsFormat.duration(report.typingSeconds))."
    )
    StatsTile(
      title: "Speaking rate", value: StatsFormat.rate(report.wordsPerMinute),
      detail: report.wordsPerMinute.map {
        "\(StatsFormat.decimal($0 / Double(max(1, report.typingWordsPerMinute))))× your typing speed."
      } ?? "Words per minute of speech.")
    StatsTile(
      title: "Dictations", value: StatsFormat.count(report.dictations),
      detail: report.averageWords.map {
        "\(StatsFormat.decimal($0, digits: 0)) words each on average."
      } ?? "Dictations that produced text.")
    StatsTile(
      title: "Speaking time", value: StatsFormat.duration(report.speakingSeconds),
      detail: "Plus \(StatsFormat.duration(report.latencySeconds)) waiting for text.")
    StatsTile(
      title: "Streak", value: Self.days(report.currentStreakDays),
      detail:
        "Best \(Self.days(report.bestStreakDays)). Active on \(Self.days(report.activeDays)) in this range."
    )
  }

  private static func days(_ count: Int) -> String { "\(count) \(count == 1 ? "day" : "days")" }

  @ViewBuilder private func wordsSection(_ report: StatsReport) -> some View {
    if store.settings.bool("PRIVACY_MODE") {
      StatsCard(title: "Words") { note("Hidden while “Hide dictated words on screen” is on.") }
    } else if !store.stats.tracksWords {
      StatsCard(title: "Words") {
        HStack {
          note("Word usage is not being tracked. Existing counts are kept.")
          Spacer()
          Button("Turn on") {
            store.settings.set("STATS", "true")
            store.settings.set("STATS_WORDS", "true")
          }.controlSize(.small)
        }
      }
    } else {
      HStack(alignment: .top, spacing: 16) {
        wordCard(
          "Most used words",
          "\(StatsFormat.count(report.distinctWords)) distinct words. Common function words are not counted.",
          report.topWords)
        wordCard("Rarely used words", "Words you dictate least often.", report.rareWords)
      }
    }
  }

  private func wordCard(_ title: String, _ subtitle: String, _ words: [StatsWordCount]) -> some View
  {
    StatsCard(title: title, subtitle: subtitle) {
      if words.isEmpty { note("No words counted yet.") } else { StatsWordList(words: words) }
    }
  }

  private func details(_ report: StatsReport) -> some View {
    Grid(alignment: .leading, horizontalSpacing: 32, verticalSpacing: 8) {
      GridRow {
        LabeledRows([
          "Characters": StatsFormat.count(report.characters),
          "Longest dictation": report.longestWords == 0
            ? "None" : "\(StatsFormat.count(report.longestWords)) words",
        ])
      }
      GridRow {
        LabeledRows([
          "Median latency": LatencySnapshot.milliseconds(report.medianLatencyMs),
          "Empty or failed turns": StatsFormat.count(report.attempts - report.dictations),
        ])
      }
      GridRow {
        LabeledRows([
          "First dictation": report.firstDate.map(Self.day) ?? "None",
          "Typing speed assumed": "\(report.typingWordsPerMinute) wpm",
        ])
      }
    }
    .font(.callout)
  }

  private static func day(_ date: Date) -> String {
    date.formatted(.dateTime.day().month().year())
  }

  private func emptyState(_ report: StatsReport) -> some View {
    StatsCard {
      ContentUnavailableView {
        Label(
          report.range == .all
            ? "No dictations yet" : "No dictations \(report.range.title.lowercased())",
          systemImage: "chart.bar.xaxis")
      } description: {
        Text(
          report.range == .all
            ? "Hold \(store.shortcutLabel) and speak. Your words, speaking rate, and time saved will appear here."
            : "Pick a wider range or dictate something.")
      }
      .frame(maxWidth: .infinity, minHeight: 220)
    }
  }

  private var trackingOffBanner: some View {
    HStack {
      Label("Stats tracking is off. New dictations are not counted.", systemImage: "pause.circle")
      Spacer()
      Button("Turn on") { store.settings.set("STATS", "true") }
        .controlSize(.small).disabled(store.settings.isOverridden("STATS"))
    }
    .secondary(.callout)
    .padding(.horizontal, 20).padding(.vertical, 8)
    .background(.bar)
  }

  private func note(_ text: String) -> some View {
    Text(text).secondary(.callout).frame(maxWidth: .infinity, alignment: .leading)
  }

  private func sinceDetail(_ report: StatsReport) -> String? {
    guard report.range == .all, let first = report.firstDate else { return nil }
    return "Since \(Self.day(first))."
  }

  private func seriesSubtitle(_ report: StatsReport) -> String {
    switch report.bucket {
    case .hour: "Per hour"
    case .day: "Per day"
    case .month: "Per month"
    }
  }
}
