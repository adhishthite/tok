// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation

/// Serial ownership of the local JSONL file and its in-memory index.
final class MetricsQueueFile: @unchecked Sendable {
  private let url: URL
  private let queue: DispatchQueue
  private let limit: Int
  private var lines: [String] = []

  init(directory: URL, queue: DispatchQueue, limit: Int) {
    self.url = directory.appendingPathComponent("metrics-queue.jsonl")
    self.queue = queue
    self.limit = limit
  }

  func submit(
    _ action: Action, completion: @escaping @MainActor @Sendable ([String], String?) -> Void
  ) {
    queue.async {
      dispatchPrecondition(condition: .notOnQueue(.main))
      do {
        try self.apply(action)
      } catch {
        return
      }
      let lines = self.lines
      let payload = lines.last.flatMap(Self.prettyJSON)
      DispatchQueue.main.async { completion(lines, payload) }
    }
  }

  func flush() async {
    await withCheckedContinuation { continuation in
      queue.async { DispatchQueue.main.async { continuation.resume() } }
    }
  }

  private func apply(_ action: Action) throws {
    switch action {
    case .load:
      let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
      lines = text.split(separator: "\n").map(String.init)
      if lines.count > limit {
        let retained = Array(lines.suffix(limit))
        try rewrite(retained)
        lines = retained
      }
    case .append(let data):
      let line = String(decoding: data, as: UTF8.self)
      if lines.count >= limit {
        let retained = Array(lines.suffix(limit - 1)) + [line]
        try rewrite(retained)
        lines = retained
      } else {
        try append(data)
        lines.append(line)
      }
    case .delete:
      lines = []
      if FileManager.default.fileExists(atPath: url.path) {
        try FileManager.default.removeItem(at: url)
      }
    }
  }

  private func prepareDirectory() throws {
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
  }

  private func append(_ data: Data) throws {
    try prepareDirectory()
    let descriptor = open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW, 0o600)
    guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    defer { try? handle.close() }
    try handle.write(contentsOf: data + Data("\n".utf8))
  }

  private func rewrite(_ lines: [String]) throws {
    try prepareDirectory()
    let temporary = url.deletingLastPathComponent().appendingPathComponent(
      ".metrics-\(UUID().uuidString).tmp")
    let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
    guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
    defer { try? FileManager.default.removeItem(at: temporary) }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    try handle.write(contentsOf: Data((lines.joined(separator: "\n") + "\n").utf8))
    try handle.close()
    guard rename(temporary.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
  }

  private static func prettyJSON(_ line: String) -> String? {
    guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)),
      let pretty = try? JSONSerialization.data(
        withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    else { return nil }
    return String(decoding: pretty, as: UTF8.self)
  }
}
