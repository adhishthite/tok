// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation
import Observation
import TokEngine

/// Records opt-in usage metrics to a local queue. This build has no sender:
/// events stay on this Mac until a transport ships in a later release, and
/// the queue is capped so it cannot grow without bound.
@MainActor
@Observable
final class MetricsStore {
  static let installIDKey = "TokMetricsInstallID"
  static let installIDCreatedKey = "TokMetricsInstallIDCreated"
  static let firstLaunchKey = "TokMetricsFirstLaunch"
  static let rotationDays = 90
  nonisolated static let queueLimit = 500

  private(set) var enabled = false
  private(set) var installID = ""
  var queuedCount: Int { queuedPayloads.count }
  private(set) var queuedPayloads: [String] = []
  private(set) var lastPayload: String?
  @ObservationIgnored private let defaults: UserDefaults
  @ObservationIgnored private let file: MetricsQueueFile
  @ObservationIgnored private var queueGeneration = 0
  @ObservationIgnored private let now: () -> Date

  init(
    defaults: UserDefaults = .standard, supportDirectory: URL,
    ioQueue: DispatchQueue = DispatchQueue(
      label: "com.adhishthite.tok.metrics-file", qos: .utility),
    now: @escaping () -> Date = Date.init
  ) {
    self.defaults = defaults
    self.file = MetricsQueueFile(
      directory: supportDirectory, queue: ioQueue, limit: Self.queueLimit)
    self.now = now
  }

  /// Applies the setting. Turning metrics off deletes anything queued.
  func configure(enabled: Bool) {
    self.enabled = enabled
    guard enabled else {
      deleteQueue()
      return
    }
    if defaults.object(forKey: Self.firstLaunchKey) == nil {
      defaults.set(now(), forKey: Self.firstLaunchKey)
    }
    installID = currentInstallID()
    submit(.load)
  }

  var daysSinceInstall: Int {
    guard let first = defaults.object(forKey: Self.firstLaunchKey) as? Date else { return 0 }
    return max(0, Int(now().timeIntervalSince(first) / 86400))
  }

  func envelope() -> MetricEnvelope {
    let os = ProcessInfo.processInfo.operatingSystemVersion
    let info = Bundle.main.infoDictionary ?? [:]
    return MetricEnvelope(
      installID: installID,
      appVersion: info["CFBundleShortVersionString"] as? String ?? "development",
      build: info["CFBundleVersion"] as? String ?? "0",
      osVersion: "\(os.majorVersion).\(os.minorVersion)", arch: Self.architecture, date: now())
  }

  /// Appends one documented event using the serial file queue.
  func record(_ event: MetricEvent) {
    guard enabled, event.undocumentedKeys.isEmpty, let data = try? event.json() else { return }
    submit(.append(data))
  }

  func resetInstallID() {
    defaults.removeObject(forKey: Self.installIDKey)
    defaults.removeObject(forKey: Self.installIDCreatedKey)
    deleteQueue()
    if enabled { installID = currentInstallID() }
  }

  func deleteQueue() {
    queueGeneration += 1
    queuedPayloads = []
    lastPayload = nil
    submit(.delete)
  }

  /// Waits for earlier file work and its state updates.
  func flush() async { await file.flush() }

  private func submit(_ action: MetricsQueueFile.Action) {
    let generation = queueGeneration
    file.submit(action) { [weak self] lines, payload in
      guard let self, self.queueGeneration == generation, self.enabled else { return }
      self.queuedPayloads = lines
      self.lastPayload = payload
    }
  }

  private func currentInstallID() -> String {
    let created = defaults.object(forKey: Self.installIDCreatedKey) as? Date
    let age = created.map { now().timeIntervalSince($0) / 86400 } ?? .infinity
    if let id = defaults.string(forKey: Self.installIDKey), age < Double(Self.rotationDays) {
      return id
    }
    let id = UUID().uuidString.lowercased()
    defaults.set(id, forKey: Self.installIDKey)
    defaults.set(now(), forKey: Self.installIDCreatedKey)
    return id
  }

  private static var architecture: String {
    #if arch(arm64)
      "arm64"
    #else
      "x86_64"
    #endif
  }
}
