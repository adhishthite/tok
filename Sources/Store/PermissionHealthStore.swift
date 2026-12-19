// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation
import Observation
import TokEngine

/// Whether the permissions macOS reports as granted still work. After an app is replaced or
/// signed again, macOS can keep showing a permission as on while refusing every use of it.
@MainActor
@Observable
final class PermissionHealthStore {
  typealias Probe = @Sendable () async -> PermissionHealthProbe.Result
  /// Nil until the first check finishes.
  private(set) var result: PermissionHealthProbe.Result?
  /// What failed, when macOS says a permission is granted and it does not work.
  var staleGrantDetail: String? {
    if case .staleGrant(let detail) = result { detail } else { nil }
  }
  /// Called once when a stale grant is found, not again while it lasts.
  @ObservationIgnored var foundStaleGrant: ((String) -> Void)?
  @ObservationIgnored private let probe: Probe
  @ObservationIgnored private let confirmationDelay: Duration
  @ObservationIgnored private let minimumInterval: TimeInterval
  @ObservationIgnored private var lastCheck = -TimeInterval.infinity
  @ObservationIgnored private var granted = false
  /// The check under way. Tests await it.
  @ObservationIgnored private(set) var check: Task<Void, Never>?

  init(
    confirmationDelay: Duration = .seconds(1), minimumInterval: TimeInterval = 5,
    probe: @escaping Probe = { await PermissionHealthProbe().check() }
  ) {
    self.confirmationDelay = confirmationDelay
    self.minimumInterval = minimumInterval
    self.probe = probe
  }

  /// Returns at once; the probe runs on its own queue. Setup calls this every second, so checks
  /// are spaced out.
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
        // A busy app in front fails the same probe, so one failure proves nothing.
        try? await Task.sleep(for: confirmationDelay)
        found = await probe()
      }
      self?.finish(found)
    }
  }

  private func finish(_ found: PermissionHealthProbe.Result) {
    check = nil
    let previous = staleGrantDetail
    // The permission may have been turned off while the probe ran.
    result = granted ? found : .denied
    if previous == nil, let detail = staleGrantDetail { foundStaleGrant?(detail) }
  }
}
