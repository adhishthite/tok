// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Charts
import SwiftUI
import TokEngine

enum StatsFormat {
  static func count(_ value: Int) -> String { value.formatted(.number.grouping(.automatic)) }

  static func duration(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "0 s" }
    let whole = Int(seconds.rounded())
    switch whole {
    case ..<60: return "\(whole) s"
    case ..<3600: return "\(whole / 60) min"
    default:
      let (hours, minutes) = (whole / 3600, whole % 3600 / 60)
      return minutes == 0 ? "\(hours) h" : "\(hours) h \(minutes) min"
    }
  }

  static func rate(_ wordsPerMinute: Double?) -> String {
    guard let wordsPerMinute, wordsPerMinute.isFinite else { return "Not measured" }
    return "\(Int(wordsPerMinute.rounded())) wpm"
  }

  static func decimal(_ value: Double, digits: Int = 1) -> String {
    value.formatted(.number.precision(.fractionLength(0...digits)))
  }

  static func change(_ fraction: Double?, against period: String?) -> String? {
    guard let fraction, let period, fraction.isFinite else { return nil }
    let percent = Int((abs(fraction) * 100).rounded())
    if percent == 0 { return "Same as \(period)" }
    return "\(percent)% \(fraction > 0 ? "more" : "fewer") than \(period)"
  }
}

private var leadingAxis: some AxisContent {
  AxisMarks(position: .leading) { _ in
    AxisGridLine()
    AxisValueLabel()
  }
}

struct StatsActivityChart: View {
  let points: [StatsSeriesPoint]
  let bucket: StatsBucket
  let range: StatsRange
  @State private var selection: Date?
  private let calendar = Calendar.current

  var body: some View {
    Chart {
      ForEach(points) { point in
        BarMark(
          x: .value("Time", point.date, unit: bucket.component),
          y: .value("Words", point.words)
        )
        .foregroundStyle(
          Color.accentColor.opacity(selected.map { $0.date == point.date } ?? true ? 1 : 0.35)
        )
        .cornerRadius(3)
      }
      if let selected {
        RuleMark(x: .value("Selected", selected.date, unit: bucket.component))
          .foregroundStyle(.secondary.opacity(0.35))
          .annotation(
            position: .top, spacing: 6,
            overflowResolution: .init(x: .fit(to: .chart), y: .disabled)
          ) { annotation(for: selected) }
      }
    }
    .chartXSelection(value: $selection)
    .chartXAxis {
      AxisMarks(values: axisValues) { _ in
        AxisGridLine()
        AxisValueLabel(format: axisFormat)
      }
    }
    .chartYAxis { leadingAxis }
    .frame(height: 220)
    .accessibilityLabel("Words dictated over time")
  }

  private var selected: StatsSeriesPoint? {
    guard let selection,
      let start = calendar.dateInterval(of: bucket.component, for: selection)?.start
    else { return nil }
    return points.first { $0.date == start }
  }

  private func annotation(for point: StatsSeriesPoint) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(point.date, format: labelFormat).font(.caption.weight(.semibold))
      Text("\(StatsFormat.count(point.words)) words · \(point.dictations) dictations")
        .font(.caption)
      if let rate = point.wordsPerMinute {
        Text(StatsFormat.rate(rate)).secondary()
      }
    }
    .padding(8)
    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
  }

  private var axisValues: AxisMarkValues {
    switch (bucket, range) {
    case (.hour, _): .stride(by: .hour, count: 6)
    case (.day, .week): .stride(by: .day)
    case (.day, _): .stride(by: .day, count: 7)
    case (.month, _): .stride(by: .month)
    }
  }

  private var axisFormat: Date.FormatStyle {
    switch (bucket, range) {
    case (.hour, _): .dateTime.hour()
    case (.day, .week): .dateTime.weekday(.abbreviated)
    case (.day, .month): .dateTime.day()
    case (.day, _): .dateTime.month(.abbreviated).day()
    case (.month, .year): .dateTime.month(.abbreviated)
    case (.month, _): .dateTime.month(.abbreviated).year(.twoDigits)
    }
  }

  private var labelFormat: Date.FormatStyle {
    switch bucket {
    case .hour: .dateTime.hour()
    case .day: .dateTime.weekday(.abbreviated).day().month(.abbreviated)
    case .month: .dateTime.month(.wide).year()
    }
  }
}

struct StatsAppsChart: View {
  let apps: [StatsAppShare]

  var body: some View {
    Chart(apps) { app in
      BarMark(x: .value("Words", app.words), y: .value("Application", app.name))
        .foregroundStyle(Color.accentColor.gradient)
        .cornerRadius(3)
        .annotation(position: .trailing, spacing: 6) {
          Text(StatsFormat.count(app.words)).secondary(.caption2).monospacedDigit()
        }
    }
    .chartXAxis(.hidden)
    .chartYScale(domain: apps.map(\.name))
    .chartYAxis { AxisMarks { _ in AxisValueLabel() } }
    .frame(height: CGFloat(max(apps.count, 1)) * 30 + 8)
    .accessibilityLabel("Words by application")
  }
}

struct StatsHourChart: View {
  let hours: [Int]

  var body: some View {
    Chart(Array(hours.enumerated()), id: \.offset) { hour, words in
      BarMark(
        xStart: .value("Start", hour), xEnd: .value("End", hour + 1),
        y: .value("Words", words)
      )
      .foregroundStyle(Color.accentColor.gradient)
    }
    .chartXScale(domain: 0...24)
    .chartXAxis {
      AxisMarks(values: [0, 6, 12, 18, 24]) { value in
        AxisGridLine()
        AxisValueLabel {
          if let hour = value.as(Int.self) { Text(Self.label(hour: hour)) }
        }
      }
    }
    .chartYAxis { leadingAxis }
    .frame(height: 160)
    .accessibilityLabel("Words by hour of day")
  }

  private static func label(hour: Int) -> String {
    guard
      let date = Calendar.current.date(bySettingHour: hour % 24, minute: 0, second: 0, of: Date())
    else { return "\(hour)" }
    return date.formatted(.dateTime.hour())
  }
}

struct StatsWordList: View {
  let words: [StatsWordCount]

  var body: some View {
    let shown = words.prefix(12)
    let maximum = max(1, shown.map(\.count).max() ?? 1)
    Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 7) {
      ForEach(Array(shown.enumerated()), id: \.element.id) { index, item in
        GridRow {
          Text("\(index + 1)").font(.caption).foregroundStyle(.tertiary).monospacedDigit()
            .gridColumnAlignment(.trailing)
          Text(item.word).lineLimit(1)
          Capsule()
            .fill(Color.accentColor.opacity(0.55))
            .frame(width: max(4, 72 * CGFloat(item.count) / CGFloat(maximum)), height: 5)
          Text(StatsFormat.count(item.count)).secondary(.callout)
            .monospacedDigit().gridColumnAlignment(.trailing)
        }
        .accessibilityElement(children: .combine)
      }
    }
  }
}
