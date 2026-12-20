// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import SwiftUI
import TokEngine

struct SettingsView: View {
  @State private var selection: SettingGroup? = .general

  var body: some View {
    NavigationSplitView {
      List(SettingGroup.allCases, selection: $selection) { group in
        Label(group.rawValue, systemImage: group.symbol).tag(group)
      }
      .navigationSplitViewColumnWidth(min: 170, ideal: 185, max: 210)
      .toolbar(removing: .sidebarToggle)
    } detail: {
      SettingsPane(group: selection ?? .general)
    }
    .frame(minWidth: 680, idealWidth: 740, minHeight: 480, idealHeight: 580)
  }
}

/// Renders a group's catalog rows as headed sections, with an optional trailing view per row.
struct CatalogSections<Trailing: View>: View {
  let group: SettingGroup
  var excluding: Set<String> = []
  @ViewBuilder let trailing: (SettingDefinition) -> Trailing

  var body: some View {
    let settings = SettingCatalog.all.filter { $0.group == group && !excluding.contains($0.key) }
    let titles = settings.map(\.section).reduce(into: [String]()) {
      if !$0.contains($1) { $0.append($1) }
    }
    ForEach(titles, id: \.self) { title in
      Section(title) {
        ForEach(settings.filter { $0.section == title }) { setting in
          SettingRow(setting: setting)
          trailing(setting)
        }
      }
    }
  }
}

extension CatalogSections where Trailing == EmptyView {
  init(group: SettingGroup, excluding: Set<String> = []) {
    self.init(group: group, excluding: excluding) { _ in EmptyView() }
  }
}

// MARK: - Shared building blocks

extension View {
  /// Supporting text: quieter than the control it explains.
  func secondary(_ font: Font = .caption) -> some View {
    self.font(font).foregroundStyle(.secondary)
  }

  func resetStatsDialog(isPresented: Binding<Bool>, stats: StatsViewStore) -> some View {
    confirmationDialog("Reset all dictation stats?", isPresented: isPresented) {
      Button("Reset stats", role: .destructive) { Task { await stats.clear() } }
    } message: {
      Text("Words, streaks, and time saved start again from zero. History and vocabulary are kept.")
    }
  }
}

extension Section where Parent == Text, Content: View, Footer == Text {
  init(_ title: String, footer: String, @ViewBuilder content: () -> Content) {
    self.init(content: content, header: { Text(title) }, footer: { Text(footer) })
  }
}

extension SettingsStore {
  func toggle(_ key: String) -> Binding<Bool> {
    Binding(get: { self.bool(key) }, set: { self.set(key, String($0)) })
  }
  func text(_ key: String) -> Binding<String> {
    Binding(get: { self.string(key) }, set: { self.set(key, $0) })
  }
}

/// A title and caption with controls on the trailing edge.
struct DetailRow<Controls: View>: View {
  let title: String
  let detail: String
  @ViewBuilder let controls: Controls

  var body: some View {
    LabeledContent {
      HStack { controls }
    } label: {
      Text(title)
      Text(detail).secondary()
    }
  }
}

/// Read-only name and value rows. Names must be unique within one list.
struct LabeledRows: View {
  let rows: KeyValuePairs<String, String>
  init(_ rows: KeyValuePairs<String, String>) { self.rows = rows }

  var body: some View {
    ForEach(Array(rows), id: \.key) { LabeledContent($0.key, value: $0.value) }
  }
}

struct VocabularyImportButton: View {
  @Environment(DictationStore.self) private var store
  @State private var message: String?
  @State private var error: String?

  var body: some View {
    Button("Add vocabulary from file…") {
      guard let url = FileDialogs.chooseVocabulary() else { return }
      (message, error) = (nil, nil)
      do {
        message = try store.settings.importVocabulary(from: url).message
      } catch { self.error = "Choose a readable UTF-8 text file no larger than 1 MB." }
    }.disabled(store.settings.isOverridden("CUSTOM_VOCABULARY_FILE"))
    if let error { Text(error).font(.caption).foregroundStyle(.red) }
    if let message { Text(message).secondary() }
  }
}
