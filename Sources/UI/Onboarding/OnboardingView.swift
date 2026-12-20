// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AVFoundation
import AppKit
@preconcurrency import ApplicationServices
import SwiftUI
import TokEngine

/// Explains when macOS reports a permission as enabled while denying it in practice.
struct StaleGrantNotice: View {
  let detail: String

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      Label("A permission stopped working", systemImage: "exclamationmark.triangle")
        .font(.callout.weight(.medium))
      Text(
        "macOS shows Tok as allowed, but the permission has no effect. In System Settings, open Privacy & Security, remove Tok from Accessibility and Input Monitoring, then add it again."
      )
      .secondary(.callout).fixedSize(horizontal: false, vertical: true)
      Text(detail).secondary().textSelection(.enabled)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .combine)
  }
}

private struct SetupPrivacySection: View {
  var body: some View {
    Section {
      VStack(alignment: .leading, spacing: 6) {
        Text("Audio goes to the Gemini API only while you dictate. Tok keeps no audio.")
        Text("Dictation history stays in a local database you control.")
        Text("Your API key stays in the macOS Keychain.")
      }.fixedSize(horizontal: false, vertical: true)
      SettingRow(key: "SHARE_USAGE_METRICS")
    } header: {
      Text("Privacy")
    } footer: {
      HStack {
        Text("You can change this any time in Settings > Privacy.")
        Spacer()
        Button("Privacy details", action: BundledDocument.openPrivacy).controlSize(.small)
      }
    }
  }
}

private struct ShortcutCheckView: View {
  @Environment(DictationStore.self) private var store
  @State private var monitor: Any?
  @State private var armed = false
  @State private var detected = false
  @State private var result: String?
  @State private var timeout: Task<Void, Never>?

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Button(armed ? "Press \(store.shortcutLabel)…" : "Test shortcut") {
          (armed, detected, result) = (true, false, nil)
          store.setShortcutTesting(true)
          timeout?.cancel()
          timeout = Task {
            try? await Task.sleep(for: .seconds(6))
            if !Task.isCancelled {
              finish("No key detected. Try another shortcut.", success: false)
            }
          }
        }.disabled(armed || store.dictationActive)
        if detected {
          Label("Shortcut detected", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        }
      }
      if let result { Text(result).secondary() }
      if store.hotkey == "fn" {
        Text(
          "Set “Press Globe key to” to “Do Nothing” in Keyboard settings. Some external keyboards do not send Fn to macOS."
        ).secondary()
        Button("Open Keyboard settings") { openPane("keyboard") }.font(.callout)
      }
    }
    .onAppear {
      monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { event in
        let code = event.keyCode
        let consumed = MainActor.assumeIsolated {
          guard armed, code == ShortcutSupport.keyCode(for: store.hotkey) else { return false }
          finish("Shortcut works.", success: true)
          return true
        }
        return consumed ? nil : event
      }
    }
    .onDisappear {
      if let monitor { NSEvent.removeMonitor(monitor) }
      timeout?.cancel()
      store.setShortcutTesting(false)
    }
  }

  private func finish(_ message: String, success: Bool) {
    (armed, detected, result) = (false, success, message)
    timeout?.cancel()
    store.setShortcutTesting(false)
  }
}

@MainActor private func openPane(_ preference: String) {
  NSWorkspace.shared.open(
    URL(string: "x-apple.systempreferences:com.apple.preference.\(preference)")!)
}

struct SetupStatusView: View {
  @Environment(DictationStore.self) private var store
  var onDone: (() -> Void)?

  var body: some View {
    VStack(spacing: 0) {
      VStack(alignment: .leading, spacing: 8) {
        Label("Set up Tok", systemImage: "waveform").font(.title2.weight(.semibold))
        Text("Speak naturally. Your words appear where you’re writing.").foregroundStyle(.secondary)
      }.frame(maxWidth: .infinity, alignment: .leading).padding(24)
      Form {
        Section {
          permission("Microphone", granted: store.permissions.microphone) {
            Task {
              _ = await AVCaptureDevice.requestAccess(for: .audio)
              store.refreshPermissions()
              if !store.permissions.microphone { openPane("security?Privacy_Microphone") }
            }
          }
          permission("Accessibility", granted: store.permissions.accessibility) {
            let options =
              [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
            openPane("security?Privacy_Accessibility")
          }
          permission("Input Monitoring", granted: store.permissions.inputMonitoring) {
            _ = CGRequestListenEventAccess()
            openPane("security?Privacy_ListenEvent")
          }
          if let detail = store.staleGrantDetail { StaleGrantNotice(detail: detail) }
        } header: {
          Text("Allow dictation")
        } footer: {
          VStack(alignment: .leading, spacing: 8) {
            Text(
              "Tok needs these permissions to capture your voice, detect the shortcut, and paste text. The microphone closes between dictations by default."
            )
            if !store.permissions.accessibility || !store.permissions.inputMonitoring {
              Text("If Tok isn’t listed in System Settings, click + and add this copy of the app.")
              Button("Show Tok in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
              }
              .controlSize(.small)
              .help("Reveals the running copy of Tok to add in System Settings.")
            }
          }
        }
        APIKeySection()
        Section("Choose a shortcut") {
          SettingRow(key: "HOTKEY")
          ShortcutCheckView()
        }
        SetupPrivacySection()
        Section {
          VocabularyImportButton()
        } footer: {
          Text("Vocabulary is optional. New terms are added to your existing vocabulary.")
        }
      }.formStyle(.grouped)
      Divider()
      HStack {
        Text(
          store.needsSetup
            ? "Complete the permissions and API-key steps."
            : "Ready. Open a document and try your shortcut."
        ).secondary(.callout)
        Spacer()
        Button("Done") { onDone?() }.buttonStyle(.borderedProminent).disabled(store.needsSetup)
          .keyboardShortcut(.defaultAction)
        // Zero-size button keeps Escape bound without showing a second visible control.
        Button("Close setup") { if !store.needsSetup { onDone?() } }
          .keyboardShortcut(.cancelAction)
          .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
      }.padding(20)
    }.frame(minWidth: 540, idealWidth: 580, minHeight: 620, idealHeight: 700)
      .task {
        while !Task.isCancelled {
          store.refreshPermissions()
          try? await Task.sleep(for: .seconds(1))
        }
      }
  }

  private func permission(_ name: String, granted: Bool, action: @escaping () -> Void) -> some View
  {
    HStack {
      Label(name, systemImage: granted ? "checkmark.circle.fill" : "circle")
      Spacer()
      if granted {
        Text("Allowed").foregroundStyle(.secondary)
      } else {
        Button("Enable", action: action).accessibilityLabel("Enable \(name)")
      }
    }
  }
}
