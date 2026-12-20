// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AppKit
import SwiftUI
import TokEngine

struct PostProcessingDetailsView: View {
  let metrics: PostProcessingMetrics

  var body: some View {
    VStack(spacing: 8) {
      LabeledRows([
        "Model": metrics.model ?? "Not recorded",
        "Added time": LatencySnapshot.milliseconds(metrics.latencyMs),
        "Input tokens": LatencySnapshot.tokens(metrics.inputTokens),
        "Output tokens": LatencySnapshot.tokens(metrics.outputTokens),
        "Thinking tokens": LatencySnapshot.tokens(metrics.thinkingTokens),
        "Estimated cost": LatencySnapshot.cost(metrics.costUSD, digits: 6),
        "App context": metrics.appContextUsed ? "Included" : "Not included",
      ])
      if let reason = metrics.failureDescription {
        Text(reason).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
      }
    }.font(.caption).padding(.top, 8)
  }
}

struct LatencySummaryView: View {
  let snapshot: LatencySnapshot?

  var body: some View {
    HStack(alignment: .top, spacing: 28) {
      VStack(alignment: .leading, spacing: 6) {
        Text("Latest dictation").font(.headline)
        Text(LatencySnapshot.milliseconds(snapshot?.total)).font(.title).monospacedDigit()
        Text(snapshot.map { "\($0.route) · \($0.delivery)" } ?? "Dictate to see timing here.")
          .secondary()
      }
      .help(
        "Time from key release to paste dispatch or clipboard delivery. Paste dispatch does not confirm receipt by the destination app."
      )
      Spacer(minLength: 0)
      VStack(alignment: .leading, spacing: 8) {
        LabeledRows([
          "Audio finish": LatencySnapshot.milliseconds(snapshot?.capture),
          "Transcription": LatencySnapshot.milliseconds(snapshot?.transcription),
          "Cleanup": snapshot?.postProcessing.map {
            $0.status == "off" ? "Off" : LatencySnapshot.milliseconds($0.latencyMs)
          } ?? "Not recorded",
          "Delivery": LatencySnapshot.milliseconds(snapshot?.injection),
        ])
        if let metrics = snapshot?.postProcessing, metrics.status != "off" {
          Text(metrics.displayStatus).secondary()
          DisclosureGroup("Cleanup details") { PostProcessingDetailsView(metrics: metrics) }
            .font(.caption)
        }
      }.font(.callout).monospacedDigit().frame(width: 250)
    }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
      .background(Color(nsColor: .windowBackgroundColor))
  }
}

struct DiagnosticLogView: View {
  let entries: [DiagnosticEntry]
  let clear: () -> Void
  var saveReport: () -> Void = {}
  @State private var search = ""
  @State private var issuesOnly = false
  @State private var selection: Set<UUID> = []

  private var filtered: [DiagnosticEntry] {
    entries.reversed().filter { $0.matches(search, issuesOnly: issuesOnly) }
  }
  private var selected: [DiagnosticEntry] { entries.filter { selection.contains($0.id) } }

  var body: some View {
    VStack(spacing: 0) {
      Table(filtered, selection: $selection) {
        TableColumn("Time") { row in
          Text(row.receivedAt, format: .dateTime.hour().minute().second()).monospacedDigit()
        }.width(90)
        TableColumn("Level") { row in
          Label(row.level.rawValue, systemImage: row.level.symbol)
            .labelStyle(.iconOnly)
            .foregroundStyle(
              row.level == .error ? Color.red : row.level == .warning ? .orange : .secondary
            )
            .help(row.level.rawValue)
        }.width(45)
        TableColumn("Category", value: \.category).width(min: 70, ideal: 90, max: 140)
        TableColumn("Message") { row in
          Text(row.message).font(.system(.caption, design: .monospaced)).lineLimit(1)
        }
      }
      .overlay {
        if filtered.isEmpty {
          ContentUnavailableView(
            entries.isEmpty ? "No events yet" : "No matching events",
            systemImage: "list.bullet.rectangle",
            description: Text(
              entries.isEmpty
                ? "Events from this session appear here." : "Try another search or show all events."
            ))
        }
      }
      .onCopyCommand { selected.map { NSItemProvider(object: $0.line as NSString) } }
      if selected.count == 1, let entry = selected.first {
        Divider()
        ScrollView {
          Text(entry.message).font(.system(.callout, design: .monospaced))
            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(12)
        }.frame(height: 100)
      }
    }
    .searchable(text: $search, prompt: "Search events")
    .toolbar {
      ToolbarItem {
        Picker("Show", selection: $issuesOnly) {
          Text("All events").tag(false)
          Text("Warnings and errors").tag(true)
        }.pickerStyle(.menu)
      }
      ToolbarItem {
        Button("Save diagnostics report…", systemImage: "square.and.arrow.down") { saveReport() }
          .help("Saves timing, warnings, and non-secret settings to a file. Never your API key.")
      }
      ToolbarItem {
        Button("Clear log", systemImage: "trash") {
          clear()
          selection.removeAll()
        }
        .disabled(entries.isEmpty).help("Clear this session’s log. Saved dictations are kept.")
      }
    }
  }
}

private struct MetricsPayloadView: View {
  @Environment(DictationStore.self) private var store
  @State private var expanded = false

  var body: some View {
    DisclosureGroup(isExpanded: $expanded) {
      if !store.metrics.enabled {
        Text("Usage metrics are off. Nothing is recorded.").secondary()
      } else if let payload = store.metrics.lastPayload {
        ScrollView {
          Text(payload).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        }.frame(maxHeight: 220)
        HStack {
          Button("Copy all queued events") {
            FileDialogs.copy(store.metrics.queuedPayloads.joined(separator: "\n"))
          }
          Button("Delete queued events") { store.metrics.deleteQueue() }
          Spacer()
        }.controlSize(.small)
      } else {
        Text("Usage metrics are on. No events recorded yet.").secondary()
      }
    } label: {
      Text(
        store.metrics.enabled
          ? "Usage metrics: \(store.metrics.queuedCount) queued locally, nothing sent"
          : "Usage metrics: off"
      ).font(.callout)
    }
    .padding(.horizontal, 12).padding(.vertical, 8)
  }
}

struct DiagnosticsView: View {
  @Environment(DictationStore.self) private var store

  var body: some View {
    VStack(spacing: 0) {
      LatencySummaryView(snapshot: store.lastLatency)
      Divider()
      if let detail = store.staleGrantDetail {
        StaleGrantNotice(detail: detail).padding(.horizontal, 12).padding(.vertical, 8)
        Divider()
      }
      DiagnosticLogView(
        entries: store.diagnostics, clear: store.clearDiagnostics,
        saveReport: { Task { await store.saveDiagnosticsReport() } })
      Divider()
      MetricsPayloadView()
      Divider()
      VStack(alignment: .leading, spacing: 2) {
        Text("Build \(BuildIdentity.revision)")
        Text("A rolling log is kept at \(diagnosticsLogPath)")
      }.frame(maxWidth: .infinity, alignment: .leading)
        .secondary().textSelection(.enabled).padding(.horizontal, 12).padding(.vertical, 6)
    }.frame(minWidth: 720, idealWidth: 860, minHeight: 460)
  }

  private var diagnosticsLogPath: String {
    store.settings.supportDirectory.appendingPathComponent("diagnostics.log").path
  }
}
