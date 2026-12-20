// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AppKit
import SwiftUI

struct MenuBarLabel: View {
  @Environment(DictationStore.self) private var store

  var body: some View {
    Image(systemName: store.status.symbol)
      .accessibilityLabel("Tok, \(store.status.rawValue)")
  }
}

struct StatusMenu: View {
  @Environment(DictationStore.self) private var store
  @Environment(\.openWindow) private var openWindow
  @Environment(\.openSettings) private var openSettings

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(spacing: 10) {
        Image(nsImage: NSApplication.shared.applicationIconImage)
          .resizable().interpolation(.high).frame(width: 36, height: 36)
          .accessibilityHidden(true)
        Text("Tok").font(.title3.weight(.semibold))
        Text(BuildIdentity.version).font(.caption).foregroundStyle(.tertiary).padding(.top, 3)
        Spacer()
        Text(store.isPaused ? "Paused" : store.shortcutLabel)
          .secondary(.system(.callout, design: .rounded).weight(.medium))
          .padding(.horizontal, 8).padding(.vertical, 4)
          .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
      }
      if store.settings.keychainError != nil {
        Text("Tok can’t read your API key from Keychain.").foregroundStyle(.secondary)
        Button("Retry Keychain") { store.settings.retryKeychain() }
          .buttonStyle(.borderedProminent)
      } else if store.needsSetup {
        Text("Finish setup to start dictating.").foregroundStyle(.secondary)
        Button("Set up Tok") { store.showSetup?() }.buttonStyle(.borderedProminent)
      } else {
        if store.staleGrantDetail != nil {
          Text("A permission stopped working.").secondary(.callout)
          Button("Repair permissions") { store.showSetup?() }
        }
        if let error = store.lastError { errorRow(error) }
        if !store.settings.bool("PRIVACY_MODE"), !store.lastText.isEmpty {
          if let delivery = store.lastDelivery { Text(delivery).secondary() }
          Text(store.lastText).font(.callout).lineLimit(4).textSelection(.enabled)
          Button("Copy last dictation", systemImage: "doc.on.doc") { store.copyLastDictation() }
            .buttonStyle(.borderless).font(.callout)
        } else if store.lastError == nil {
          Text(store.isPaused ? "Resume when you’re ready." : prompt).secondary(.callout)
        }
      }
      navigationButton("Vocabulary", symbol: "character.book.closed") { store.showVocabulary?() }
      navigationButton("History", symbol: "clock") { show("history") }
      navigationButton("Stats", symbol: "chart.bar.xaxis", detail: statsDetail) { show("stats") }
      Divider()
      Group {
        Toggle("Hide dictated words", isOn: store.settings.toggle("PRIVACY_MODE"))
        Toggle("Play sounds", isOn: store.settings.toggle("SOUND_FEEDBACK"))
      }.toggleStyle(.checkbox).controlSize(.small)
      Divider()
      HStack {
        Button("Settings…") {
          openSettings()
          focusWindow("com_apple_SwiftUI_Settings_window")
        }.keyboardShortcut(",")
        Spacer()
        Button(store.isPaused ? "Resume" : "Pause") { store.setPaused(!store.isPaused) }
        Button("Quit") { NSApplication.shared.terminate(nil) }.keyboardShortcut("q")
      }.controlSize(.small)
      #if DEBUG
        Menu("Developer") {
          Button("Preview overlay") { store.previewHUD() }
          Button("Diagnostics") { show("diagnostics") }
        }.menuStyle(.borderlessButton).secondary()
      #endif
    }
    .padding(18).frame(width: 300, alignment: .leading)
    .onAppear {
      store.refreshPermissions()
      store.stats.refreshGlance()
    }
  }

  private var prompt: String {
    ShortcutPrompt.menu(
      shortcut: store.shortcutLabel,
      toggleMode: store.settings.string("HOTKEY_MODE") == "toggle")
  }

  private func errorRow(_ error: String) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 6) {
      Text(error).secondary(.callout)
      Spacer(minLength: 0)
      Button("Diagnostics") { show("diagnostics") }
        .buttonStyle(.borderless).secondary()
        .help("Opens timing, warnings, and errors for this dictation.")
      Button("Dismiss", systemImage: "xmark.circle") { store.dismissLastError() }
        .labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(.secondary)
        .help("Dismisses the last dictation error.")
    }
  }

  private var statsDetail: String? {
    let words = store.stats.wordsToday
    return words > 0 ? "\(StatsFormat.count(words)) today" : nil
  }

  private func navigationButton(
    _ title: String, symbol: String, detail: String? = nil, action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      HStack(spacing: 10) {
        Image(systemName: symbol).secondary(.system(size: 15, weight: .regular))
          .frame(width: 22, height: 22).accessibilityHidden(true)
        Text(title).font(.callout).foregroundStyle(.primary)
        Spacer()
        if let detail { Text(detail).font(.caption).foregroundStyle(.tertiary) }
        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
          .accessibilityHidden(true)
      }.padding(.vertical, 3).contentShape(.rect)
    }.buttonStyle(.borderless)
  }

  private func show(_ id: String) {
    openWindow(id: id)
    focusWindow(id)
  }

  /// Menu-bar apps are inactive while the popover is open, so SwiftUI windows need explicit focus.
  private func focusWindow(_ id: String) {
    DispatchQueue.main.async {
      let window = NSApplication.shared.windows.first { $0.identifier?.rawValue == id }
      window?.makeKeyAndOrderFront(nil)
      NSApplication.shared.activate(ignoringOtherApps: true)
    }
  }
}
