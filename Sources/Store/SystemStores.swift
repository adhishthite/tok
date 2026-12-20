// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation
import Observation
import ServiceManagement
import Sparkle
import TokEngine

/// Bridges Sparkle callbacks to dictation activity so checks and relaunches defer during turns.
@MainActor
final class UpdateDelegate: NSObject, SPUUpdaterDelegate {
  var isDictationActive: () -> Bool = { false }
  private var postponedRelaunch: (() -> Void)?

  func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
    guard isDictationActive() else { return }
    throw NSError(
      domain: "com.adhishthite.tok.update", code: 1,
      userInfo: [NSLocalizedDescriptionKey: "Deferred: a dictation is in progress."])
  }

  func updater(
    _ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
    untilInvokingBlock installHandler: @escaping () -> Void
  ) -> Bool {
    guard isDictationActive() else { return false }
    postponedRelaunch = installHandler
    return true
  }

  func dictationEnded() {
    let handler = postponedRelaunch
    postponedRelaunch = nil
    handler?()
  }
}

@MainActor
@Observable
final class UpdateStore {
  private(set) var configured = false
  private(set) var canCheck = false
  @ObservationIgnored private var controller: SPUStandardUpdaterController?
  @ObservationIgnored private var observation: NSKeyValueObservation?
  @ObservationIgnored private let delegate = UpdateDelegate()
  @ObservationIgnored var isDictationActive: () -> Bool = { false } {
    didSet { delegate.isDictationActive = isDictationActive }
  }
  /// Stored mirror of Sparkle's SUEnableAutomaticChecksKey so @Observable triggers redraws.
  var automaticChecks = false {
    didSet { controller?.updater.automaticallyChecksForUpdates = automaticChecks }
  }

  func dictationEnded() { delegate.dictationEnded() }

  func start() {
    guard controller == nil, let url = BuildIdentity.updateFeed, url.host?.isEmpty == false,
      url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
      let key = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
      Data(base64Encoded: key)?.count == 32
    else { return }
    var allowed = url.scheme == "https"
    #if DEBUG
      allowed = allowed || url.scheme == "http" && ["127.0.0.1", "localhost"].contains(url.host)
    #endif
    guard allowed else { return }
    delegate.isDictationActive = isDictationActive
    let controller = SPUStandardUpdaterController(
      startingUpdater: false, updaterDelegate: delegate, userDriverDelegate: nil)
    self.controller = controller
    observation = controller.updater.observe(\.canCheckForUpdates, options: [.initial, .new]) {
      [weak self] _, change in
      let enabled = change.newValue ?? false
      Task { @MainActor [weak self] in self?.canCheck = enabled }
    }
    configured = true
    controller.startUpdater()
    automaticChecks = controller.updater.automaticallyChecksForUpdates
  }

  func check() { controller?.checkForUpdates(nil) }
}

@MainActor
@Observable
final class LoginItemStore {
  private(set) var status = SMAppService.Status.notRegistered
  private(set) var changing = false
  private(set) var error: String?
  var enabled: Bool { status == .enabled || status == .requiresApproval }

  func refresh() { status = SMAppService.mainApp.status }

  func setEnabled(_ enabled: Bool) async {
    guard !changing else { return }
    changing = true
    defer {
      changing = false
      refresh()
    }
    do {
      if enabled {
        try SMAppService.mainApp.register()
      } else {
        try await SMAppService.mainApp.unregister()
      }
      error = nil
    } catch {
      self.error = "Could not change startup behavior. Review Tok in Login Items."
    }
  }

  func openLoginItems() { SMAppService.openSystemSettingsLoginItems() }
}

/// Checks whether permissions macOS reports as granted actually work.
@MainActor
@Observable
final class PermissionHealthStore {
  typealias Probe = @Sendable () async -> PermissionHealthProbe.Result
  private(set) var result: PermissionHealthProbe.Result?
  var staleGrantDetail: String? {
    if case .staleGrant(let detail) = result { detail } else { nil }
  }
  @ObservationIgnored var foundStaleGrant: ((String) -> Void)?
  @ObservationIgnored private let probe: Probe
  @ObservationIgnored private let confirmationDelay: Duration
  @ObservationIgnored private let minimumInterval: TimeInterval
  @ObservationIgnored private var lastCheck = -TimeInterval.infinity
  @ObservationIgnored private var granted = false
  @ObservationIgnored private(set) var check: Task<Void, Never>?

  init(
    confirmationDelay: Duration = .seconds(1), minimumInterval: TimeInterval = 5,
    probe: @escaping Probe = { await PermissionHealthProbe().check() }
  ) {
    self.confirmationDelay = confirmationDelay
    self.minimumInterval = minimumInterval
    self.probe = probe
  }

  func refresh(granted: Bool) {
    self.granted = granted
    guard granted else {
      result = .denied
      return
    }
    let now = ProcessInfo.processInfo.systemUptime
    guard check == nil, now - lastCheck >= minimumInterval else { return }
    lastCheck = now
    check = Task { [weak self, probe, confirmationDelay] in
      var found = await probe()
      if case .staleGrant = found {
        // A busy frontmost app fails the same probe; confirm once before reporting.
        try? await Task.sleep(for: confirmationDelay)
        found = await probe()
      }
      self?.finish(found)
    }
  }

  private func finish(_ found: PermissionHealthProbe.Result) {
    check = nil
    let previous = staleGrantDetail
    result = granted ? found : .denied
    if previous == nil, let detail = staleGrantDetail { foundStaleGrant?(detail) }
  }
}

struct MicrophoneChoice: Identifiable, Equatable {
  let id: String
  let label: String

  static func options(devices: [InputDeviceCatalog.Device], selection: String) -> [Self] {
    let defaultName = devices.first(where: \.isDefault)?.name
    var result: [Self] = [
      Self(id: "", label: defaultName.map { "System Default (\($0))" } ?? "System Default"),
      Self(id: "auto", label: "Automatic"),
    ]
    var used: Set<String> = ["", "auto"]
    for device in devices.sorted(using: KeyPathComparator(\.name, comparator: .localizedStandard)) {
      let value = device.uid.isEmpty ? device.name : device.uid
      if used.insert(value).inserted { result.append(Self(id: value, label: device.name)) }
    }
    if !used.contains(selection) {
      let saved = InputDeviceCatalog.match(selection, in: devices)
      let label = saved.map { "\($0.name) (saved choice)" } ?? "Unavailable microphone"
      result.append(
        Self(id: selection, label: selection.lowercased() == "auto" ? "Automatic" : label))
    }
    return result
  }
}

@MainActor
@Observable
final class MicrophoneListStore {
  private(set) var devices: [InputDeviceCatalog.Device] = []
  @ObservationIgnored private var changes: AudioDeviceChanges?
  @ObservationIgnored private var refreshTask: Task<Void, Never>?
  /// Coalesces changes that arrive while a device query is running into one more query.
  @ObservationIgnored private var needsRefresh = false

  func start() {
    guard changes == nil else { return }
    changes = AudioDeviceChanges { [weak self] in
      Task { @MainActor [weak self] in self?.refresh() }
    }
    refresh()
  }

  func stop() {
    changes = nil
    refreshTask?.cancel()
    refreshTask = nil
  }

  func refresh() {
    guard changes != nil else { return }
    needsRefresh = refreshTask != nil
    guard !needsRefresh else { return }
    refreshTask = Task { [weak self] in
      let devices = await Task.detached(priority: .utility) {
        InputDeviceCatalog.inputDevices()
      }.value
      guard !Task.isCancelled, let self else { return }
      self.devices = devices
      self.refreshTask = nil
      if self.needsRefresh { self.refresh() }
    }
  }
}
