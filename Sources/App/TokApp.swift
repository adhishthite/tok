// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AppKit
import SwiftUI
import TokEngine

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
  let store = DictationStore()
  private let setupWindow = SetupWindow()
  private let vocabularyWindows = VocabularyWindows()
  private let arguments = ProcessInfo.processInfo.arguments

  func applicationDidFinishLaunching(_ notification: Notification) {
    guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
    store.showSetup = { [weak self] in
      if let self { self.setupWindow.show(store: self.store) }
    }
    store.showVocabulary = { [weak self] in
      if let self { self.vocabularyWindows.show(settings: self.store.settings) }
    }
    vocabularyWindows.connect(to: store.settings)
    store.start()
    // Build 15 TypeSafe leftovers are removed at launch regardless of the history setting.
    let configuration = store.settings.configuration
    Task.detached(priority: .utility) {
      Keychain.deleteRetiredTypeSafeKey()
      HistoryRetiredColumns.removeIfPresent(configuration: configuration)
    }
    if store.needsSetup || arguments.contains("--show-setup") { store.showSetup?() }
    if arguments.contains("--hud-demo") { store.previewHUD() }
    #if DEBUG
      runMicrophoneProbeIfRequested()
    #endif
  }

  #if DEBUG
    private func runMicrophoneProbeIfRequested() {
      let delayed = arguments.contains("--probe-microphone-delayed")
      guard delayed || arguments.contains("--probe-microphone") else { return }
      let prepareInput = arguments.contains("--prepare-microphone")
      store.setPaused(true)
      Task {
        var report: [String: Any]
        do {
          if delayed { try await Task.sleep(for: .seconds(6)) }
          let measured = try await MicrophoneProbe.measure(prepareInput: prepareInput)
          report = [
            "startup_ms": measured.startup.map(\.readinessMilliseconds),
            "main_thread_setup_ms": measured.startup.map(\.synchronousSetupMilliseconds),
            "pid": ProcessInfo.processInfo.processIdentifier, "success": true,
          ]
          if let preparation = measured.preparation {
            report["preparation_ms"] = preparation.milliseconds
            report["prepared_engine_running"] = preparation.engineRunning
            report["prepared_audio_unit_status"] = preparation.audioUnitStatus
            report["prepared_audio_unit_running"] = preparation.audioUnitRunning
          }
        } catch { report = ["success": false, "error_code": (error as NSError).code] }
        let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
        try? data?.write(
          to: URL(fileURLWithPath: "/tmp/tok-microphone-probe.json"), options: .atomic)
        store.setPaused(false)
      }
    }
  #endif

  func applicationWillTerminate(_ notification: Notification) { store.stop(terminating: true) }
  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    guard NSDocumentController.shared.hasEditedDocuments else { return .terminateNow }
    NSDocumentController.shared.reviewUnsavedDocuments(
      withAlertTitle: "Save vocabulary changes?", cancellable: true, delegate: self,
      didReviewAllSelector: #selector(reviewedDocuments(_:didReviewAll:contextInfo:)),
      contextInfo: nil)
    return .terminateLater
  }

  @objc private func reviewedDocuments(
    _ controller: NSDocumentController, didReviewAll: Bool, contextInfo: UnsafeMutableRawPointer?
  ) { NSApplication.shared.reply(toApplicationShouldTerminate: didReviewAll) }
}

@main
struct TokApp: App {
  @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

  var body: some Scene {
    MenuBarExtra {
      StatusMenu().environment(delegate.store)
    } label: {
      MenuBarLabel().environment(delegate.store)
    }.menuBarExtraStyle(.window)
    Settings { SettingsView().environment(delegate.store) }.windowToolbarStyle(.unifiedCompact)
    Window("History", id: "history") { HistoryView().environment(delegate.store) }
      .defaultSize(width: 1000, height: 640)
    Window("Stats", id: "stats") { StatsView().environment(delegate.store) }
      .defaultSize(width: 1040, height: 760)
    Window("Tok diagnostics", id: "diagnostics") { DiagnosticsView().environment(delegate.store) }
      .defaultSize(width: 760, height: 480)
  }
}
