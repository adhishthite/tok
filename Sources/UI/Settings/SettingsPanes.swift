// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AppKit
import SwiftUI
import TokEngine

/// Detail column for one `SettingGroup`.
struct SettingsPane: View {
  let group: SettingGroup
  @Environment(DictationStore.self) private var store

  var body: some View {
    Form { sections }
      .id(group)
      .formStyle(.grouped)
      .navigationTitle(group.rawValue)
      .safeAreaInset(edge: .top, spacing: 0) {
        if store.settingsPending {
          Label("Changes will apply after this dictation.", systemImage: "clock")
            .secondary(.callout).frame(maxWidth: .infinity).padding(.vertical, 8)
            .background(.bar)
        }
      }
  }

  @ViewBuilder private var sections: some View {
    switch group {
    case .general:
      LoginItemSection()
      UpdateSection()
      CatalogSections(group: group)
      Section("Permissions") { Button("Review permissions") { store.showSetup?() } }
    case .transcription:
      APIKeySection()
      CatalogSections(group: group)
    case .audio: CatalogSections(group: group)
    case .appearance:
      CatalogSections(group: group) { setting in
        if setting.key == "HUD_REVEAL" { Button("Preview overlay") { store.previewHUD() } }
      }
    case .vocabulary:
      VocabularyEditorSection()
      CatalogSections(group: group)
    case .privacy:
      PrivacyStatementsSection()
      CatalogSections(
        group: group,
        excluding: ["HISTORY_RETENTION_DAYS", "SHARE_USAGE_METRICS", "STATS", "STATS_WORDS"])
      HistoryRetentionSection()
      StatsSection()
      MetricsSection()
    case .advanced:
      CatalogSections(group: group)
      MaintenanceSection()
    case .about: AboutSections()
    }
  }
}

private struct LoginItemSection: View {
  @Environment(DictationStore.self) private var store
  @Environment(\.scenePhase) private var phase

  var body: some View {
    let login = store.loginItem
    Section("Startup") {
      Toggle(
        "Open Tok at login",
        isOn: Binding(get: { login.enabled }, set: { on in Task { await login.setEnabled(on) } })
      ).disabled(login.changing)
      if login.status == .requiresApproval {
        Text("Allow Tok in Login Items to finish enabling startup.").secondary()
        Button("Open Login Items") { login.openLoginItems() }
      }
      if let error = login.error {
        Text(error).secondary()
        Button("Review Login Items") { login.openLoginItems() }
      }
    }
    .onAppear { login.refresh() }
    .onChange(of: phase) { if phase == .active { login.refresh() } }
  }
}

private struct UpdateSection: View {
  @Environment(DictationStore.self) private var store

  var body: some View {
    @Bindable var updates = store.updates
    Section("Updates") {
      LabeledContent("Version", value: BuildIdentity.version)
      Button("Check for updates…") { updates.check() }.disabled(!updates.canCheck)
      if updates.configured {
        Toggle("Check for updates automatically", isOn: $updates.automaticChecks)
      } else {
        Text("Updates are unavailable in this build.").secondary()
      }
    }
  }
}

enum ConnectionCheckStatus {
  case unchecked, checking, connected, failed

  var style: (label: String, symbol: String, color: Color) {
    switch self {
    case .unchecked: ("Not checked", "questionmark.circle", .secondary)
    case .checking: ("Checking…", "arrow.triangle.2.circlepath", .secondary)
    case .connected: ("Connected", "checkmark.circle.fill", .green)
    case .failed: ("Not connected", "xmark.circle.fill", .red)
    }
  }
}

struct APIKeySection: View {
  @Environment(DictationStore.self) private var store
  @State private var key = ""
  @State private var checkStatus = ConnectionCheckStatus.unchecked
  @State private var result: String?
  @State private var checkTask: Task<Void, Never>?
  private var testing: Bool { checkStatus == .checking }

  var body: some View {
    Section {
      if let error = store.settings.keychainError {
        LabeledContent {
          Button("Retry Keychain") {
            result =
              store.settings.retryKeychain()
              ? nil : "Keychain is still unavailable. Unlock it in Keychain Access, then retry."
          }.disabled(testing)
        } label: {
          Text("Keychain is unavailable")
          Text(error.localizedDescription)
        }
      }
      LabeledContent("API key") {
        SecureField(
          "API key", text: $key,
          prompt: Text(store.settings.hasAPIKey ? "Paste a new key" : "Paste your Gemini API key")
        )
        .labelsHidden().textFieldStyle(.roundedBorder).frame(width: 280).autocorrectionDisabled()
        .disabled(store.settings.apiKeyProvidedByEnvironment || testing)
      }
      .onChange(of: key) {
        if !testing && (!key.isEmpty || checkStatus == .failed) { invalidateCheck() }
      }
      HStack {
        Button(key.isEmpty ? "Test connection" : "Test and save", action: check)
          .disabled(testing || (key.isEmpty && !store.settings.hasAPIKey))
        Spacer()
        if checkStatus != .unchecked {
          let style = checkStatus.style
          HStack(spacing: 6) {
            if testing {
              ProgressView().controlSize(.small)
              Text(style.label)
            } else {
              Label(style.label, systemImage: style.symbol)
            }
          }
          .font(.callout.weight(.medium)).foregroundStyle(style.color)
          .padding(.horizontal, 10).padding(.vertical, 5)
          .background(style.color.opacity(0.12), in: Capsule())
          .accessibilityElement(children: .combine)
          .help("Result of the latest connection test.")
        }
      }
      if store.settings.apiKeyProvidedByEnvironment {
        Text("API key supplied by environment.").secondary()
      }
      Link("Get an API key", destination: URL(string: "https://aistudio.google.com/apikey")!)
        .font(.callout)
      if let result { Text(result).font(.callout).foregroundStyle(.red) }
    } header: {
      Text("Gemini connection")
    } footer: {
      VStack(alignment: .leading, spacing: 6) {
        if store.settings.hasAPIKey {
          Label("Saved in Keychain", systemImage: "checkmark.shield")
        }
        Text(
          "Your key stays in the macOS Keychain. Tok sends audio to Gemini only while you dictate.")
        Text(
          "Google may review Free tier requests under its terms. Google does not use Paid tier prompts or responses to improve its products."
        )
        Link(
          "Gemini API terms", destination: URL(string: "https://aistudio.google.com/docs/terms")!)
      }
    }
    .onChange(of: store.settings.values) { invalidateCheck() }
    .onChange(of: store.settings.overrides) { invalidateCheck() }
    .onDisappear { invalidateCheck() }
  }

  private func check() {
    let candidate = key
    (checkStatus, result) = (.checking, nil)
    checkTask = Task {
      do {
        if candidate.isEmpty {
          try await store.settings.testConnection()
        } else {
          try await store.settings.validateAndSaveAPIKey(candidate)
          try Task.checkCancellation()
          key = ""
        }
        try Task.checkCancellation()
        checkStatus = .connected
      } catch {
        guard !Task.isCancelled else { return }
        (checkStatus, result) = (.failed, error.localizedDescription)
      }
    }
  }

  private func invalidateCheck() {
    checkTask?.cancel()
    (checkTask, checkStatus, result) = (nil, .unchecked, nil)
  }
}

private struct VocabularyEditorSection: View {
  @Environment(DictationStore.self) private var store

  var body: some View {
    let configuration = store.settings.configuration
    Section("Editor") {
      Button("Open Vocabulary editor") { store.showVocabulary?() }
      VocabularyImportButton()
      Text(
        Self.summary(
          count: configuration.recognitionVocabulary.count,
          dropped: configuration.customVocabularyDropped)
      )
      .font(.caption)
      .foregroundStyle(configuration.customVocabularyDropped > 0 ? .orange : .secondary)
    }
  }

  private static func summary(count: Int, dropped: Int) -> String {
    if dropped > 0 {
      return
        "\(count) terms sent. \(dropped) more exceed the \(EngineConfiguration.vocabularyLimit)-term limit and are not sent."
    }
    if count > EngineConfiguration.vocabularyRecommended {
      return
        "\(count) terms sent. Recognition works best near \(EngineConfiguration.vocabularyRecommended) terms."
    }
    return count == 1 ? "1 term sent for recognition." : "\(count) terms sent for recognition."
  }
}

/// Documents bundled with the app. PRIVACY.md is the same file the repository carries.
enum BundledDocument {
  static func open(_ name: String, _ type: String = "txt") {
    if let url = Bundle.main.url(forResource: name, withExtension: type) {
      NSWorkspace.shared.open(url)
    }
  }
  static func openPrivacy() { open("PRIVACY", "md") }
}

private struct PrivacyStatementsSection: View {
  @Environment(DictationStore.self) private var store
  @Environment(\.openWindow) private var openWindow

  private func statement(
    _ emoji: String, _ title: String, _ detail: String, action: String? = nil,
    perform: @escaping () -> Void = {}
  ) -> some View {
    HStack(alignment: .top, spacing: 12) {
      Text(emoji).font(.title3).frame(width: 26, alignment: .center).accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        Text(title).fontWeight(.medium)
        Text(detail).secondary(.callout)
      }.fixedSize(horizontal: false, vertical: true)
      Spacer(minLength: 12)
      if let action { Button(action, action: perform).controlSize(.small).fixedSize() }
    }
    .padding(.vertical, 4)
    .accessibilityElement(children: .combine)
  }

  var body: some View {
    Section("Leaves this Mac") {
      statement(
        "🎙️", "Audio, only while you dictate",
        "Sent to the Gemini API only to transcribe it. Tok keeps no audio.")
      statement(
        "📖", "Vocabulary for recognition",
        "Vocabulary terms are sent to Gemini to help recognize them.")
      statement(
        "💡", "Vocabulary suggestions, when requested",
        "Sends recent history, vocabulary, corrections, and any context you provide to Gemini.")
      statement(
        "✨", "Optional dictation cleanup",
        "When enabled, sends the transcript to Gemini. App-aware formatting also sends the app name and identifier."
      )
      statement(
        "🔑", "Your API key, in the request header",
        "Stored in the macOS Keychain. Sent only to Google.", action: "Open Keychain Access"
      ) {
        if let url = NSWorkspace.shared.urlForApplication(
          withBundleIdentifier: "com.apple.keychainaccess")
        {
          NSWorkspace.shared.openApplication(at: url, configuration: .init())
        }
      }
      statement(
        "📊", "Usage metrics, only if you turn them on",
        "Off by default. Never transcripts, audio, vocabulary, or your key.",
        action: "View queued events"
      ) { openWindow(id: "diagnostics") }
      statement(
        "🔄", "Update checks", "Fetch a signed appcast. No profile information is sent.",
        action: "Open appcast"
      ) { if let feed = BuildIdentity.updateFeed { NSWorkspace.shared.open(feed) } }
    }
    Section("How Google handles requests") {
      Text(
        "Tok sends “store”: false on Gemini REST requests to opt out of default request storage where supported."
      )
      Text(
        "Google may review Free tier prompts and responses under its terms. Google does not use Paid tier prompts or responses to improve its products."
      )
      Text(
        "Gemini 4 models such as Gemini Helium can store implicit cache prefixes of 4,096 tokens or more on encrypted SSD storage for up to 12 hours. Tok sends cacheControl with mode OFF to opt out of new cache writes. Google documents that this takes effect on January 12, 2027."
      )
    }
    Section {
      statement(
        "🗂️", "Dictation history", "A local database on this Mac. Retention is set below.",
        action: "Show history file"
      ) {
        let raw = store.settings.configuration.historyDbPath
        let path = raw.isEmpty ? "~/Library/Application Support/Tok/history.db" : raw
        FileDialogs.reveal(URL(fileURLWithPath: NSString(string: path).expandingTildeInPath))
      }
      statement(
        "📈", "Dictation stats",
        "Counts, timing, app names, and per-day word usage in a local database. Never full transcripts.",
        action: "Show stats file"
      ) { FileDialogs.reveal(store.stats.fileURL ?? store.settings.supportDirectory) }
      statement(
        "📖", "Vocabulary and learned corrections",
        "Stored as local files. Vocabulary is sent for recognition; corrections are also sent when you request suggestions.",
        action: "Show vocabulary file"
      ) { FileDialogs.reveal(store.settings.resolvedVocabularyURL) }
      statement(
        "🙈", "Dictated words during screen sharing",
        "The overlay and menu can hide them while you share your screen.")
    } header: {
      Text("Stays on this Mac")
    } footer: {
      Button("Read the full privacy document", action: BundledDocument.openPrivacy)
        .controlSize(.small).padding(.top, 4)
    }
  }
}

private struct HistoryRetentionSection: View {
  @Environment(DictationStore.self) private var store
  @State private var pending = 0
  @State private var confirm = false
  private static let key = "HISTORY_RETENTION_DAYS"

  var body: some View {
    Section(
      "Retention",
      footer:
        "A limited retention period automatically deletes older dictations and observed corrections."
    ) {
      Picker("Keep history", selection: days) {
        Text("Forever").tag(0)
        Text("7 days").tag(7)
        Text("30 days").tag(30)
        Text("90 days").tag(90)
        Text("1 year").tag(365)
      }.disabled(store.settings.isOverridden(Self.key))
      if let error = store.retentionError { Text(error).secondary() }
      if let error = store.historyError { Text(error).font(.caption).foregroundStyle(.red) }
    }
    .confirmationDialog("Delete history older than \(pending) days?", isPresented: $confirm) {
      Button("Delete older history", role: .destructive) {
        store.settings.set(Self.key, String(pending))
      }
    } message: {
      Text("Existing older records will be deleted. Vocabulary and settings are kept.")
    }
  }

  /// A limited period deletes records, so it applies only after confirmation.
  private var days: Binding<Int> {
    Binding(
      get: { Int(store.settings.string(Self.key)) ?? 0 },
      set: { value in
        if value == 0 {
          store.settings.set(Self.key, "0")
        } else {
          (pending, confirm) = (value, true)
        }
      })
  }
}

private struct StatsSection: View {
  @Environment(DictationStore.self) private var store
  @Environment(\.openWindow) private var openWindow
  @State private var confirmReset = false

  var body: some View {
    Section(
      "Dictation stats",
      footer: "Stats stay on this Mac and survive history retention and clearing."
    ) {
      SettingRow(key: "STATS")
      SettingRow(key: "STATS_WORDS")
      DetailRow(title: "Stats database", detail: "Counts and timing only, kept apart from history.")
      {
        Button("Open") { openWindow(id: "stats") }
        Button("Reset…", role: .destructive) { confirmReset = true }
      }
    }
    .resetStatsDialog(isPresented: $confirmReset, stats: store.stats)
  }
}

private struct MetricsSection: View {
  @Environment(DictationStore.self) private var store
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    let metrics = store.metrics
    Section(
      "Usage metrics",
      footer:
        "This version keeps events on this Mac and sends nothing. A later version that sends them will say so in its release notes and here."
    ) {
      SettingRow(key: "SHARE_USAGE_METRICS")
      if metrics.enabled {
        LabeledContent {
          Button("Reset") { metrics.resetInstallID() }
        } label: {
          Text("Install ID")
          Text(metrics.installID).secondary(.caption.monospaced()).textSelection(.enabled)
        }
        DetailRow(title: "Queued events", detail: Self.summary(metrics.queuedCount)) {
          Button("View") { openWindow(id: "diagnostics") }
          Button("Delete") { metrics.deleteQueue() }.disabled(metrics.queuedCount == 0)
        }
      }
    }
  }

  private static func summary(_ count: Int) -> String {
    switch count {
    case 0: "None recorded yet."
    case 1: "1 event, kept locally."
    default: "\(count) events, kept locally."
    }
  }
}

private struct MaintenanceSection: View {
  @Environment(DictationStore.self) private var store
  @Environment(\.openWindow) private var openWindow
  @State private var confirmReset = false

  var body: some View {
    Section("Maintenance") {
      Button("Open diagnostics") { openWindow(id: "diagnostics") }
      Button("Reset settings…", role: .destructive) { confirmReset = true }
    }
    .confirmationDialog("Reset Tok’s settings?", isPresented: $confirmReset) {
      Button("Reset settings", role: .destructive) { store.settings.reset() }
    } message: {
      Text("Your API key, history, and vocabulary are kept.")
    }
  }
}

private struct AboutSections: View {
  @Environment(DictationStore.self) private var store
  @State private var copiedReport = false

  var body: some View {
    Section {
      HStack(alignment: .center, spacing: 18) {
        Image(nsImage: NSApplication.shared.applicationIconImage)
          .resizable().interpolation(.high).frame(width: 84, height: 84)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 3) {
          Text("Tok").font(.title.weight(.semibold))
          Text("Push-to-talk dictation for macOS.").foregroundStyle(.secondary)
          Text("Version \(BuildIdentity.version)").secondary(.callout).padding(.top, 6)
          Text("Source revision \(BuildIdentity.revision)")
            .font(.caption).foregroundStyle(.tertiary).textSelection(.enabled)
        }
        Spacer(minLength: 0)
      }
      .padding(.vertical, 8)
      .accessibilityElement(children: .combine)
    }
    Section("Support") {
      Button("Check for updates…") { store.updates.check() }.disabled(!store.updates.canCheck)
      DetailRow(title: "Build details", detail: BuildIdentity.report) {
        Button(copiedReport ? "Copied" : "Copy") {
          FileDialogs.copy(BuildIdentity.report)
          copiedReport = true
          Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            copiedReport = false
          }
        }
      }
      Link(
        "Release notes",
        destination: URL(string: "https://github.com/adhishthite/tok-releases/releases")!)
    }
    Section("Developer") {
      LabeledContent("Made by", value: "Adhish Thite")
      Link("GitHub", destination: URL(string: "https://github.com/adhishthite")!)
    }
    Section("License") {
      LabeledContent("License", value: "Apache License 2.0")
      LabeledContent(BuildIdentity.copyright) {
        Button("Read") { BundledDocument.open("Tok-LICENSE") }
      }
      DetailRow(title: "Privacy", detail: "What stays on this Mac and what leaves it.") {
        Button("Read", action: BundledDocument.openPrivacy)
      }
    }
    Section("Acknowledgements") {
      Text("Transcription is provided by the Gemini API. Tok is not a Google product.")
        .foregroundStyle(.secondary)
      DetailRow(title: "Sparkle", detail: "Software updates. MIT License.") {
        Button("Read") { BundledDocument.open("Sparkle-LICENSE") }
      }
    }
  }
}
