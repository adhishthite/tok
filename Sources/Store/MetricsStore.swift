// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation
import Observation
import TokEngine

/// Serial ownership of the local JSONL metrics queue file and its in-memory index.
final class MetricsQueueFile: @unchecked Sendable {
  enum Action: Sendable {
    case load
    case append(Data)
    case delete
  }

  private let files: SerialFileStore
  private let url: URL
  private let limit: Int
  private var lines: [String] = []

  init(directory: URL, queue: DispatchQueue, limit: Int) {
    self.files = SerialFileStore(directory: directory, queue: queue)
    self.url = directory.appendingPathComponent("metrics-queue.jsonl")
    self.limit = limit
  }

  func submit(
    _ action: Action, completion: @escaping @MainActor @Sendable ([String], String?) -> Void
  ) {
    files.async {
      dispatchPrecondition(condition: .notOnQueue(.main))
      guard (try? self.apply(action)) != nil else { return }
      let snapshot = self.lines
      let payload = snapshot.last.flatMap(Self.prettyJSON)
      DispatchQueue.main.async { completion(snapshot, payload) }
    }
  }

  func flush() async { await files.flush() }

  private func apply(_ action: Action) throws {
    switch action {
    case .load:
      lines = files.text(at: url).split(separator: "\n").map(String.init)
      if lines.count > limit { try rewrite(lines.suffix(limit)) }
    case .append(let data):
      let line = String(decoding: data, as: UTF8.self)
      if lines.count >= limit {
        try rewrite(lines.suffix(limit - 1) + [line])
      } else {
        try files.append(data + Data("\n".utf8), to: url)
        lines.append(line)
      }
    case .delete:
      lines = []
      if FileManager.default.fileExists(atPath: url.path) {
        try FileManager.default.removeItem(at: url)
      }
    }
  }

  private func rewrite(_ retained: ArraySlice<String>) throws {
    try files.writeAtomically(
      Data((retained.joined(separator: "\n") + "\n").utf8), to: url, tempPrefix: "metrics")
    lines = Array(retained)
  }

  private static func prettyJSON(_ line: String) -> String? {
    guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)),
      let pretty = try? JSONSerialization.data(
        withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    else { return nil }
    return String(decoding: pretty, as: UTF8.self)
  }
}

/// Records opt-in usage metrics to a capped local queue. This build has no network sender.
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

  func configure(enabled: Bool) {
    self.enabled = enabled
    guard enabled else { return deleteQueue() }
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
    (queuedPayloads, lastPayload) = ([], nil)
    submit(.delete)
  }

  func flush() async { await file.flush() }

  private func submit(_ action: MetricsQueueFile.Action) {
    let generation = queueGeneration
    file.submit(action) { [weak self] lines, payload in
      guard let self, self.queueGeneration == generation, self.enabled else { return }
      (self.queuedPayloads, self.lastPayload) = (lines, payload)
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
