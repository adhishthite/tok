// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation
import MetricKit

/// Local MetricKit crash and hang diagnostics stored on one serial queue for user-saved reports.
final class CrashDiagnostics: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
  /// About 10 reports and 2 MB on disk at most; PRIVACY.md states both.
  static let defaultMaxFiles = 10
  static let defaultMaxBytes = 2 * 1024 * 1024

  private let files: SerialFileStore
  var directory: URL { files.directory }
  private let maxFiles: Int
  private let maxBytes: Int
  /// Orders files written in the same millisecond; accessed on `files.queue` only.
  private var sequence = 0
  /// Main thread only.
  private(set) var isRegistered = false

  init(
    supportDirectory: URL, maxFiles: Int = CrashDiagnostics.defaultMaxFiles,
    maxBytes: Int = CrashDiagnostics.defaultMaxBytes
  ) {
    files = SerialFileStore(
      directory: supportDirectory.appendingPathComponent("crash-diagnostics", isDirectory: true),
      label: "com.adhishthite.tok.crash-diagnostics")
    self.maxFiles = maxFiles
    self.maxBytes = maxBytes
  }

  /// Once per launch. Subscription lasts for the app run so pausing never stops crash reporting.
  func register() {
    guard !isRegistered else { return }
    MXMetricManager.shared.add(self)
    isRegistered = true
  }

  func didReceive(_ payloads: [MXDiagnosticPayload]) {
    store(
      payloads.flatMap { payload in
        (payload.crashDiagnostics ?? []).map { ("crash", $0.jsonRepresentation()) }
          + (payload.hangDiagnostics ?? []).map { ("hang", $0.jsonRepresentation()) }
      })
  }

  /// Writes each entry to its own 0o600 file, skipping entries larger than `maxBytes`.
  func store(_ entries: [(kind: String, json: Data)]) {
    guard !entries.isEmpty else { return }
    files.sync {
      guard (try? files.prepareDirectory()) != nil else { return }
      let stamp = String(format: "%013.0f", Date().timeIntervalSince1970 * 1000)
      for entry in entries where entry.json.count <= maxBytes {
        sequence += 1
        let name = String(format: "%@-%06d-%@.json", stamp, sequence, entry.kind)
        files.createOwnerFile(at: directory.appendingPathComponent(name), contents: entry.json)
      }
      trim()
    }
  }

  func reportSection() -> String {
    files.sync {
      let stored = storedFiles()
      guard !stored.isEmpty else { return "" }
      return stored.reduce("\nCrash and hang diagnostics (MetricKit, unsymbolicated):\n") {
        $0 + "--- \($1.url.lastPathComponent)\n\(files.text(at: $1.url))\n"
      }
    }
  }

  func clear() {
    files.sync { _ = try? FileManager.default.removeItem(at: directory) }
  }

  private func trim() {
    var stored = storedFiles()
    var total = stored.reduce(0) { $0 + $1.size }
    while !stored.isEmpty, stored.count > maxFiles || total > maxBytes {
      let oldest = stored.removeFirst()
      try? FileManager.default.removeItem(at: oldest.url)
      total -= oldest.size
    }
  }

  private func storedFiles() -> [(url: URL, size: Int)] {
    let urls =
      (try? FileManager.default.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: [.fileSizeKey])) ?? []
    return urls.filter { $0.pathExtension == "json" }
      .sorted { $0.lastPathComponent < $1.lastPathComponent }
      .map { ($0, (try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
  }
}
