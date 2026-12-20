// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AppKit
import SwiftUI
import TokEngine

enum HistoryCostLabel {
  static func total(metered: Bool) -> String {
    metered ? "Cost (metered)" : "Estimated cost (from audio length)"
  }

  static func transcription(metered: Bool) -> String {
    metered ? "Transcription cost" : "Transcription cost (estimated)"
  }

  static func summary(_ statistics: HistoryStatistics) -> String {
    let basis: String
    if statistics.unmeteredCount == 0 {
      basis = "Estimated from reported usage and configured token prices."
    } else if statistics.meteredCount == 0 {
      basis = "Estimated from audio length and configured token prices. No usage was reported."
    } else {
      basis =
        "Reported usage covers \(statistics.meteredCount) of \(statistics.count) dictations. "
        + "The rest is estimated from audio length."
    }
    guard statistics.unpricedCleanupCount > 0 else { return basis }
    return basis + " Some cleanup requests did not report usage and are not included."
  }
}

struct HistoryMetric: View {
  let title: String
  let value: String

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(value).font(.title3.weight(.semibold)).monospacedDigit()
      Text(title).secondary()
    }.frame(maxWidth: .infinity, alignment: .leading)
  }
}

struct HistoryDetail: View {
  let entry: HistoryEntry

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 18) {
        Text(entry.date, format: .dateTime.day().month().hour().minute())
          .foregroundStyle(.secondary)
        Text(entry.text.isEmpty ? "No transcript" : entry.text).textSelection(.enabled)
        if !entry.error.isEmpty { Text(entry.error).foregroundStyle(.secondary) }
        Divider()
        LabeledRows([
          "Application": entry.app.isEmpty ? "Unknown" : entry.app,
          "Delivery": entry.delivery.isEmpty
            ? DeliveryLabel.outcome(entry.outcome) : DeliveryLabel.delivery(entry.delivery),
          HistoryCostLabel.total(metered: entry.metered): LatencySnapshot.cost(entry.cost),
          "Status": DeliveryLabel.outcome(entry.outcome),
        ])
        if let metrics = entry.postProcessing {
          LabeledContent("Cleanup", value: metrics.displayStatus)
          if metrics.status != "off" {
            DisclosureGroup("Cleanup details") { PostProcessingDetailsView(metrics: metrics) }
          }
        }
        DisclosureGroup("Technical details") {
          VStack(spacing: 10) { LabeledRows(technicalDetails) }.font(.caption).padding(.top, 10)
        }
      }.padding(20)
    }.frame(minWidth: 260, idealWidth: 320, maxWidth: 400)
  }

  private var technicalDetails: KeyValuePairs<String, String> {
    [
      "Audio duration": entry.audioSeconds.map { String(format: "%.2f s", $0) } ?? "Not measured",
      "Route": entry.route,
      "Model": entry.model,
      "Event queue": LatencySnapshot.milliseconds(entry.eventQueueMs),
      "Capture start": LatencySnapshot.milliseconds(entry.captureStartMs),
      "Capture": LatencySnapshot.milliseconds(entry.captureMs),
      "First interim": LatencySnapshot.milliseconds(entry.firstInterimMs),
      "First token": LatencySnapshot.milliseconds(entry.firstTokenMs),
      "Transcription": LatencySnapshot.milliseconds(entry.apiMs),
      HistoryCostLabel.transcription(metered: entry.metered):
        LatencySnapshot.cost(entry.transcriptionCost),
      "Injection": LatencySnapshot.milliseconds(entry.injectionMs),
      "Total": LatencySnapshot.milliseconds(entry.totalMs),
      "Ready again": LatencySnapshot.milliseconds(entry.readyMs),
      "Input tokens": LatencySnapshot.tokens(entry.inputTokens),
      "Output tokens": LatencySnapshot.tokens(entry.outputTokens),
      "Finish": entry.finishMode,
    ]
  }
}

struct HistoryView: View {
  @Environment(DictationStore.self) private var store
  @State private var confirmDelete = false
  @State private var confirmClear = false

  var body: some View {
    @Bindable var history = store.history
    let statistics = history.statistics
    let nothingSelected = history.selection.isEmpty
    VStack(spacing: 0) {
      HStack(spacing: 24) {
        HistoryMetric(title: "Completed", value: String(statistics.count))
        HistoryMetric(title: "Words", value: String(statistics.words))
        HistoryMetric(
          title: "Estimated cost",
          value: LatencySnapshot.cost(statistics.cost, digits: 3)
            + (statistics.unpricedCleanupCount > 0 ? "+" : "")
        ).help(HistoryCostLabel.summary(statistics))
        HistoryMetric(
          title: "Median latency", value: LatencySnapshot.milliseconds(statistics.medianMs))
        HistoryMetric(
          title: "95th percentile", value: LatencySnapshot.milliseconds(statistics.p95Ms))
      }.padding(20)
      Divider()
      HSplitView {
        Table(history.entries, selection: $history.selection) {
          TableColumn("Date") { row in
            Text(row.date, format: .dateTime.month().day().hour().minute())
          }.width(min: 120, ideal: 150, max: 180)
          TableColumn("Dictation") { row in
            Text(row.preview.isEmpty ? row.outcome : row.preview).lineLimit(1)
          }
          TableColumn("Application", value: \.app).width(min: 80, ideal: 120, max: 180)
          TableColumn("Latency") { row in
            Text(LatencySnapshot.milliseconds(row.totalMs)).monospacedDigit()
          }.width(95)
        }
        .contextMenu {
          Button("Copy") { history.copySelection() }.disabled(nothingSelected)
          Button("Delete…", role: .destructive) { confirmDelete = true }
            .disabled(nothingSelected)
        }
        .onCopyCommand {
          let text = history.selectedText
          return text.isEmpty ? [] : [NSItemProvider(object: text as NSString)]
        }
        .onDeleteCommand { if !nothingSelected { confirmDelete = true } }
        .overlay {
          if history.entries.isEmpty && !history.loading {
            ContentUnavailableView(
              history.search.isEmpty ? "No dictations yet" : "No matching dictations",
              systemImage: "text.bubble",
              description: Text(
                history.search.isEmpty
                  ? "Your saved dictations will appear here." : "Try another search or date range.")
            )
          }
        }
        if history.selection.count == 1,
          let entry = history.entries.first(where: { history.selection.contains($0.id) })
        {
          HistoryDetail(entry: entry)
        }
      }
      if history.totalCount > history.entries.count {
        HStack {
          Text("Showing \(history.entries.count) of \(history.totalCount)")
            .secondary(.callout)
          Spacer()
          if history.canShowMore {
            Button("Show more") { history.showMore() }
          } else {
            Text("Export CSV to read the rest.").font(.caption).foregroundStyle(.tertiary)
          }
        }.padding(8)
      }
      if let error = history.error { Text(error).font(.callout).foregroundStyle(.red).padding(8) }
    }
    .searchable(text: $history.search, prompt: "Search dictations")
    .toolbar {
      ToolbarItem {
        Picker("Date range", selection: $history.days) {
          Text("Today").tag(1)
          Text("7 days").tag(7)
          Text("30 days").tag(30)
          Text("All time").tag(0)
        }.pickerStyle(.segmented).frame(width: 280)
      }
      ToolbarItem {
        Menu {
          Button("Export CSV…") { Task { await history.exportCSV() } }
          Button("Delete selected…", role: .destructive) { confirmDelete = true }
            .disabled(nothingSelected)
          Divider()
          Button("Clear all history…", role: .destructive) { confirmClear = true }
        } label: {
          Label("History actions", systemImage: "ellipsis.circle")
        }
      }
    }
    .frame(minWidth: 760, minHeight: 460)
    .task {
      history.visible = true
      history.configure(path: store.settings.configuration.historyDbPath)
      history.reload()
    }
    .onDisappear { history.visible = false }
    .confirmationDialog("Delete selected dictations?", isPresented: $confirmDelete) {
      Button("Delete dictations", role: .destructive) { Task { await history.deleteSelection() } }
    }
    .confirmationDialog("Clear all dictation history?", isPresented: $confirmClear) {
      Button("Clear history", role: .destructive) { Task { await history.clear() } }
    } message: {
      Text(
        "This removes saved dictations and observed corrections. Vocabulary and settings are kept.")
    }
  }
}
