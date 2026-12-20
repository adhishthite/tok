// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation
import Observation
import TokEngine
import TokHUD

enum DictationStatus: String {
  case paused = "Paused"
  case setup = "Setup required"
  case ready = "Ready"
  case starting = "Starting microphone"
  case listening = "Listening"
  case locked = "Locked"
  case processing = "Transcribing"
  case microphoneReleased = "Microphone released"
  case error = "Needs attention"
  case noSpeech = "No speech detected"

  var symbol: String {
    switch self {
    case .paused: "pause.circle"
    case .setup, .error: "exclamationmark.circle"
    case .ready: "waveform"
    case .starting, .processing: "ellipsis.circle"
    case .listening: "mic.fill"
    case .locked: "lock.fill"
    case .microphoneReleased: "mic.slash"
    case .noSpeech: "waveform.slash"
    }
  }
}

enum ShortcutPrompt {
  static func ready(shortcut: String, toggleMode: Bool) -> String {
    toggleMode ? "Press \(shortcut) to dictate." : "Hold \(shortcut) to dictate."
  }
  static func listening(shortcut: String, toggleMode: Bool) -> String {
    toggleMode ? "Speak, then press \(shortcut) to paste." : "Speak, then release to paste."
  }
  static func wake(shortcut: String, toggleMode: Bool) -> String {
    toggleMode
      ? "Press \(shortcut) to wake the microphone." : "Hold \(shortcut) to wake the microphone."
  }
  static func menu(shortcut: String, toggleMode: Bool) -> String {
    toggleMode ? "Press \(shortcut) and speak." : "Hold \(shortcut) and speak."
  }
}

enum DeliveryLabel {
  static func delivery(_ code: String) -> String {
    switch code {
    case "dispatched": "Paste dispatched"
    case "copied": "Copied to clipboard"
    case "failed": "Delivery failed"
    default: "Delivery not confirmed"
    }
  }
  static func menuDelivery(_ code: String?) -> String? {
    switch code {
    case "dispatched": "Pasted"
    case "copied": "Copied to clipboard"
    case "failed": "Could not deliver"
    case "unconfirmed": "Delivery not confirmed"
    default: nil
    }
  }
  static func outcome(_ code: String) -> String {
    switch code {
    case "success": "Completed"
    case "delivery_failed": "Could not deliver"
    case "empty": "No speech"
    case "error": "Failed"
    case "cancelled": "Cancelled"
    default: code.replacingOccurrences(of: "_", with: " ").capitalized
    }
  }
}

enum DiagnosticLevel: String {
  case info = "Info"
  case warning = "Warning"
  case error = "Error"
  case debug = "Debug"
  var isIssue: Bool { self == .warning || self == .error }
  var symbol: String {
    switch self {
    case .info: "info.circle"
    case .warning: "exclamationmark.triangle"
    case .error: "xmark.octagon"
    case .debug: "ant"
    }
  }
}

struct DiagnosticEntry: Identifiable {
  let id = UUID()
  let receivedAt: Date
  let level: DiagnosticLevel
  let category: String
  let message: String
  let line: String

  init(line: String, receivedAt: Date = Date()) {
    self.line = line
    self.receivedAt = receivedAt
    var text = line.trimmingCharacters(in: .whitespacesAndNewlines)
    let levels: [DiagnosticLevel] = [.warning, .error, .debug]
    level = levels.first { text.hasPrefix("[\($0.rawValue.uppercased())] ") } ?? .info
    if level != .info { text.removeFirst(level.rawValue.count + 3) }
    if text.hasPrefix("["), let end = text.firstIndex(of: "]") {
      category = String(text[..<end].dropFirst())
      message = text[end...].dropFirst().trimmingCharacters(in: .whitespaces)
    } else {
      let latency = text.hasPrefix("LATENCY ")
      category = latency ? "LATENCY" : "APP"
      message = latency ? String(text.dropFirst(8)) : text
    }
  }

  func matches(_ query: String, issuesOnly: Bool) -> Bool {
    (!issuesOnly || level.isIssue) && (query.isEmpty || line.localizedStandardContains(query))
  }
}

/// Diagnostics summary with no transcript or application identity.
struct LatencySnapshot {
  let total, capture, transcription, injection, totalCost: Double?
  let route, delivery: String
  let postProcessing: PostProcessingMetrics?

  init(record: TurnRecord) {
    func valid(_ value: Double?) -> Double? { value.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } }
    postProcessing = record.postProcessing
    totalCost = valid(record.costUSD)
    total = valid(record.totalMs)
    capture = valid(record.captureFinalizeMs)
    transcription = valid(record.roundtripMs)
    injection = valid(record.injectMs)
    route = record.isLiveRoute.map { $0 ? "Live" : "REST" } ?? "Unknown route"
    delivery = DeliveryLabel.delivery(record.deliveryOutcome ?? "")
  }

  static func milliseconds(_ value: Double?) -> String {
    value.map { String(format: "%.0f ms", $0) } ?? "Not measured"
  }
  static func cost(_ value: Double?, digits: Int = 5) -> String {
    value.map { String(format: "$%.\(digits)f", $0) } ?? "Not reported"
  }
  static func tokens(_ value: Int?) -> String { value.map(String.init) ?? "Not reported" }

  /// The machine-readable line that diagnostics and the saved report carry.
  static func line(_ record: TurnRecord) -> String {
    func ms(_ value: Double?) -> String {
      value.flatMap { $0.isFinite ? String(format: "%.1fms", $0) : nil } ?? "n/a"
    }
    func usd(_ value: Double?) -> String { value.map { String(format: "%.8f", $0) } ?? "n/a" }
    func count(_ value: Int?) -> String { value.map(String.init) ?? "n/a" }
    let route = record.isLiveRoute.map { $0 ? "WS" : "REST" } ?? record.transport ?? "none"
    var fields = [
      "LATENCY route=\(route)", "capture_start=\(ms(record.captureStartMs))",
      "capture=\(ms(record.captureFinalizeMs))", "first_interim=\(ms(record.firstInterimMs))",
      "api=\(ms(record.roundtripMs))", "injection=\(ms(record.injectMs))",
      "total=\(ms(record.totalMs))", "delivery=\(record.deliveryOutcome ?? "none")",
    ]
    if let cleanup = record.postProcessing {
      fields += [
        "cleanup_status=\(cleanup.status)", "cleanup=\(ms(cleanup.latencyMs))",
        "cleanup_model=\(cleanup.model ?? "none")",
        "cleanup_input_tokens=\(count(cleanup.inputTokens))",
        "cleanup_output_tokens=\(count(cleanup.outputTokens))",
        "cleanup_thinking_tokens=\(count(cleanup.thinkingTokens))",
        "cleanup_cost_usd=\(usd(cleanup.costUSD))", "app_context=\(cleanup.appContextUsed)",
      ]
    }
    return (fields + ["total_cost_usd=\(usd(record.costUSD))"]).joined(separator: " ")
  }
}

@MainActor
@Observable
final class DictationStore: DictationEngineDelegate {
  let settings: SettingsStore
  let updates = UpdateStore()
  let loginItem = LoginItemStore()
  let history = HistoryViewStore()
  let stats = StatsViewStore()
  let metrics: MetricsStore
  let permissionHealth: PermissionHealthStore
  private(set) var status = DictationStatus.setup
  private(set) var permissions: PermissionStatus
  private(set) var message = "Grant permissions to start dictating."
  private(set) var lastText = ""
  private(set) var liveText = ""
  private(set) var lastLatencyLine = "No dictations measured yet."
  private(set) var diagnostics: [DiagnosticEntry] = []
  private(set) var lastLatency: LatencySnapshot?
  private(set) var pendingScope: SettingReloadScope?
  private(set) var retentionError: String?
  private(set) var historyError: String?
  /// Retained after `status` returns to ready so the menu still shows the last failure.
  private(set) var lastError: String?
  private(set) var lastDelivery: String?
  private(set) var hasLoaded = false
  private(set) var isPaused = false
  @ObservationIgnored var showVocabulary: (() -> Void)?
  @ObservationIgnored var showSetup: (() -> Void)?
  @ObservationIgnored let crashDiagnostics: CrashDiagnostics
  @ObservationIgnored private let currentPermissions: () -> PermissionStatus
  @ObservationIgnored private var errorReset: DispatchWorkItem?
  @ObservationIgnored private var settingsReload: DispatchWorkItem?
  @ObservationIgnored private var scheduledScope = SettingReloadScope.hot
  @ObservationIgnored private var retentionTimer: Timer?
  @ObservationIgnored private var retaining = false
  @ObservationIgnored private var lastSetupComplete: Bool?
  @ObservationIgnored private var shortcutTesting = false
  @ObservationIgnored private var hud: HUDController?
  @ObservationIgnored private var vocabularyWatcher: VocabularyWatcher?
  @ObservationIgnored private var watchedVocabularyURL: URL?
  @ObservationIgnored private var engine: DictationEngine?
  @ObservationIgnored private var diagnosticsFile: DiagnosticsFile?

  var settingsPending: Bool { pendingScope != nil }
  var staleGrantDetail: String? { permissionHealth.staleGrantDetail }
  var needsSetup: Bool { !permissions.allGranted || !settings.hasAPIKey }
  var shortcutLabel: String { settings.configuration.shortcutLabel }
  var hotkey: String { settings.configuration.hotkey }
  var dictationActive: Bool { [.starting, .listening, .locked, .processing].contains(status) }
  private func prompt(_ text: (String, Bool) -> String) -> String {
    text(shortcutLabel, settings.configuration.hotkeyMode == "toggle")
  }
  private var readyMessage: String { prompt(ShortcutPrompt.ready) }
  private static let permissionsMessage =
    "Grant microphone, Accessibility, and Input Monitoring access."

  init(
    settings: SettingsStore = SettingsStore(),
    permissionHealth: PermissionHealthStore = PermissionHealthStore(),
    currentPermissions: @escaping () -> PermissionStatus = PermissionStatus.current
  ) {
    self.settings = settings
    self.permissionHealth = permissionHealth
    self.currentPermissions = currentPermissions
    permissions = currentPermissions()
    metrics = MetricsStore(supportDirectory: settings.supportDirectory)
    crashDiagnostics = CrashDiagnostics(supportDirectory: settings.supportDirectory)
    settings.didChange = { [weak self] keys in self?.settingsChanged(keys) }
    permissionHealth.foundStaleGrant = { [weak self] detail in
      self?.appendDiagnostic("[WARNING] [PERMISSION] Granted but not working. \(detail)")
    }
  }

  func start() {
    settings.load()
    let configuration = settings.configuration
    diagnosticsFile = DiagnosticsFile(directory: settings.supportDirectory)
    crashDiagnostics.register()
    updates.isDictationActive = { [weak self] in self?.dictationActive ?? false }
    updates.start()
    configureVocabularyWatcher()
    hasLoaded = true
    configureStats()
    stats.refreshGlance()
    metrics.configure(enabled: configuration.shareUsageMetrics)
    metrics.record(
      .launch(
        envelope: metrics.envelope(), configuration: configuration,
        daysSinceInstall: metrics.daysSinceInstall))
    applyRetention()
    retentionTimer?.invalidate()
    retentionTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.applyRetention() }
    }
    hud = HUDController(configuration: configuration)
    refreshPermissions()
  }

  func stop(terminating: Bool = false) {
    let wasActive = dictationActive
    hud?.hide()
    engine?.stop(terminating: terminating)
    engine = nil
    finishDictationIfEnded(wasActive: wasActive)
  }

  func setPaused(_ paused: Bool) {
    isPaused = paused
    guard paused else { return refreshPermissions() }
    let wasActive = dictationActive
    stop()
    status = .paused
    finishDictationIfEnded(wasActive: wasActive)
  }

  private func finishDictationIfEnded(wasActive: Bool) {
    if wasActive, !dictationActive { updates.dictationEnded() }
  }

  func refreshPermissions() {
    defer { reportRuntime() }
    permissions = currentPermissions()
    permissionHealth.refresh(granted: permissions.accessibility && permissions.inputMonitoring)
    if hasLoaded, lastSetupComplete != !needsSetup {
      lastSetupComplete = !needsSetup
      metrics.record(
        .setup(
          envelope: metrics.envelope(), microphone: permissions.microphone,
          accessibility: permissions.accessibility, inputMonitoring: permissions.inputMonitoring,
          apiKey: settings.hasAPIKey))
    }
    if !permissions.allGranted, engine != nil || dictationActive {
      let wasActive = dictationActive
      stop()
      show(.setup, Self.permissionsMessage)
      finishDictationIfEnded(wasActive: wasActive)
      return
    }
    guard engine == nil, !isPaused else { return }
    if settings.loadError != nil { settings.load() }
    let blocker =
      settings.loadError
      ?? (!settings.hasAPIKey
        ? "Add a Gemini API key to start dictating."
        : permissions.allGranted ? nil : Self.permissionsMessage)
    if let blocker {
      message = blocker
      return
    }
    let engine = DictationEngine(config: settings.configuration)
    engine.delegate = self
    engine.acceptsNewCaptures = !shortcutTesting
    self.engine = engine
    engine.start()
  }

  func setShortcutTesting(_ testing: Bool) {
    shortcutTesting = testing
    engine?.acceptsNewCaptures = !testing
  }
  func previewHUD() { hud?.preview() }
  func dismissLastError() { lastError = nil }
  func copyLastDictation() { if !lastText.isEmpty { FileDialogs.copy(lastText) } }

  func settingsChanged(_ keys: Set<String>) {
    let configuration = settings.configuration
    if configuration.privacyMode { (lastText, liveText, lastDelivery) = ("", "", nil) }
    if metrics.enabled != configuration.shareUsageMetrics {
      metrics.configure(enabled: configuration.shareUsageMetrics)
    }
    configureStats()
    applyRetention()
    configureVocabularyWatcher()
    hud?.update(configuration: configuration)
    engine?.applyHotSettings(from: configuration)
    let scope = Self.reloadScope(for: keys)
    guard scope > .hot else { return }
    scheduledScope = max(scheduledScope, scope)
    schedule(\.settingsReload, after: 0.4) { store in
      store.pendingScope = max(store.pendingScope ?? .hot, store.scheduledScope)
      store.scheduledScope = .hot
      store.applyPendingSettings()
    }
  }

  /// Keys outside the catalog (including `everySetting`) always restart the engine.
  static func reloadScope(for keys: Set<String>) -> SettingReloadScope {
    keys.map { SettingCatalog[$0]?.reloadScope ?? .restartEngine }.max() ?? .hot
  }

  private func applyPendingSettings() {
    guard let scope = pendingScope, !dictationActive else { return }
    pendingScope = nil
    if scope == .reconnectLive, let engine {
      return engine.applyLiveConfiguration(settings.configuration)
    }
    history.configure(path: settings.configuration.historyDbPath)
    engine?.stop()
    engine = nil
    refreshPermissions()
  }

  private func configureVocabularyWatcher() {
    let url = settings.resolvedVocabularyURL
    guard url != watchedVocabularyURL else { return }
    vocabularyWatcher?.stop()
    vocabularyWatcher = VocabularyWatcher(url: url) { [weak self] in
      Task { @MainActor [weak self] in self?.settings.reloadVocabulary() }
    }
    watchedVocabularyURL = url
  }

  private func configureStats() {
    let configuration = settings.configuration
    stats.configure(
      directory: settings.supportDirectory, enabled: configuration.statsEnabled,
      trackWords: configuration.statsWordsEnabled,
      typingWordsPerMinute: configuration.typingWordsPerMinute)
  }

  private func applyRetention() {
    let days = settings.configuration.historyRetentionDays
    guard days > 0, !retaining else { return }
    retaining = true
    let repository = HistoryRepository(path: settings.configuration.historyDbPath)
    let cutoff = Calendar.current.date(byAdding: .day, value: -days, to: Date())!
    Task {
      defer { retaining = false }
      do {
        try await repository.prune(before: cutoff)
        retentionError = nil
        history.reload()
      } catch {
        retentionError = "Could not apply retention. Review the history database location."
      }
    }
  }

  private func schedule(
    _ slot: ReferenceWritableKeyPath<DictationStore, DispatchWorkItem?>, after delay: Double,
    _ action: @escaping (DictationStore) -> Void
  ) {
    self[keyPath: slot]?.cancel()
    let item = DispatchWorkItem { [weak self] in if let self { action(self) } }
    self[keyPath: slot] = item
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
  }

  nonisolated func engineDidEmit(_ event: EngineEvent) {
    if case .diagnostic(let line) = event, Self.isMeterLine(line) { return }
    if Thread.isMainThread {
      MainActor.assumeIsolated { consume(event) }
    } else {
      DispatchQueue.main.async { [weak self] in self?.consume(event) }
    }
  }

  /// Every visible status change replaces a lingering error, so its reset must not fire later.
  private func show(_ status: DictationStatus, _ message: String) {
    errorReset?.cancel()
    self.status = status
    self.message = message
  }

  private func consume(_ event: EngineEvent) {
    hud?.handle(event)
    let wasActive = dictationActive
    switch event {
    case .ready, .hidden: show(.ready, readyMessage)
    case .starting: show(.starting, "Getting ready…")
    case .listening:
      show(.listening, prompt(ShortcutPrompt.listening))
      liveText = ""
    case .locked: show(.locked, "Release the key. Press again to finish.")
    case .processing, .busy: show(.processing, "Finishing your dictation.")
    case .microphoneReleased: show(.microphoneReleased, prompt(ShortcutPrompt.wake))
    case .failure(let reason):
      show(reason == DictationEngine.noSpeechMessage ? .noSpeech : .error, reason)
      lastError = reason
      appendDiagnostic("[ERROR] [APP] \(reason)")
      // Mirrors the HUD error linger so the menu bar clears when the overlay does.
      schedule(\.errorReset, after: 3) { store in
        guard [.error, .noSpeech].contains(store.status) else { return }
        store.show(.ready, store.readyMessage)
        store.reportRuntime()
      }
    case .success, .cancelled:
      if case .success = event { show(.ready, "Done.") } else { show(.ready, "Cancelled.") }
      lastError = nil
    case .liveText(let text): liveText = settings.configuration.privacyMode ? "" : text
    case .turnSettled(let record): settled(record)
    case .processingStatus(let text): message = text
    case .diagnostic(let line): appendDiagnostic(line)
    case .historyError(let reason): historyError = reason
    case .captureStarted: errorReset?.cancel()
    case .audioLevel: break
    }
    finishDictationIfEnded(wasActive: wasActive)
    applyPendingSettings()
  }

  private func settled(_ record: TurnRecord) {
    history.reload()
    stats.record(record)
    metrics.record(.dictation(envelope: metrics.envelope(), record: record))
    if let text = record.text { lastText = settings.configuration.privacyMode ? "" : text }
    lastDelivery = DeliveryLabel.menuDelivery(record.deliveryOutcome)
    guard record.totalMs != nil else { return }
    lastLatency = LatencySnapshot(record: record)
    lastLatencyLine = LatencySnapshot.line(record)
    appendDiagnostic(lastLatencyLine)
    reportRuntime()
  }

  func reportRuntime() {
    RuntimeReport.write(
      status: status.rawValue, permissions: permissions, hasAPIKey: settings.hasAPIKey,
      latency: lastLatencyLine)
  }

  /// High-frequency `Log.meter` lines, dropped before they reach the main queue or disk.
  nonisolated static func isMeterLine(_ line: String) -> Bool {
    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
    return ["[STREAM] ", "🎙️  RECORDING [", "🎙️ RECORDING ["].contains { trimmed.hasPrefix($0) }
  }

  private func appendDiagnostic(_ line: String) {
    guard !line.isEmpty else { return }
    let key = settings.configuration.geminiApiKey
    let safeLine = key.isEmpty ? line : line.replacingOccurrences(of: key, with: "[redacted]")
    diagnostics.append(DiagnosticEntry(line: safeLine))
    if diagnostics.count > 300 { diagnostics.removeFirst(diagnostics.count - 300) }
    diagnosticsFile?.write(safeLine)
  }

  func clearDiagnostics() {
    diagnostics.removeAll()
    diagnosticsFile?.clear()
    crashDiagnostics.clear()
  }

  func saveDiagnosticsReport() async {
    guard
      let url = FileDialogs.save(
        as: "Tok diagnostics.txt",
        message:
          "Saves timing, warnings, and non-secret settings for troubleshooting. Never your API key."
      )
    else { return }
    let (header, file, crashes) = (reportHeader, diagnosticsFile, crashDiagnostics)
    await Task.detached(priority: .utility) {
      let body = Self.reportBody(log: file, crashes: crashes)
      try? (header + body).write(to: url, atomically: true, encoding: .utf8)
    }.value
  }

  nonisolated static func reportBody(log: DiagnosticsFile?, crashes: CrashDiagnostics) -> String {
    (log?.reportContents() ?? "") + crashes.reportSection()
  }

  private var reportHeader: String {
    let health =
      switch permissionHealth.result {
      case .healthy: "working"
      case .denied: "not granted"
      case .staleGrant(let detail): "granted but not working. \(detail)"
      case nil: "not checked"
      }
    let values = [
      "WS_ENDPOINT_ALIGNED", "SILENCE_FLUSH_MS", "CHUNK_MS", "VAD_MODE", "REST_FALLBACK_TIMEOUT",
      "HOTKEY", "HOTKEY_MODE",
    ].map { "\($0)=\(settings.string($0))\n" }.joined()
    return """
      Tok \(BuildIdentity.version), \(ProcessInfo.processInfo.operatingSystemVersionString)
      \(lastLatencyLine)
      Permissions: microphone=\(permissions.microphone) accessibility=\(permissions.accessibility) inputMonitoring=\(permissions.inputMonitoring)
      Permission check: \(health)
      Presses refused while busy: \(engine?.busyPressCount ?? 0)
      \(values)
      """
  }
}
