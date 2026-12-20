// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation

/// Shared serial-queue and owner-only file helpers for local diagnostic and queue stores.
struct SerialFileStore: Sendable {
  let directory: URL
  let queue: DispatchQueue

  init(directory: URL, queue: DispatchQueue) {
    self.directory = directory
    self.queue = queue
  }

  init(directory: URL, label: String) {
    self.init(directory: directory, queue: DispatchQueue(label: label, qos: .utility))
  }

  func async(_ work: @escaping @Sendable () -> Void) { queue.async(execute: work) }
  func sync<T: Sendable>(_ work: () throws -> T) rethrows -> T { try queue.sync(execute: work) }

  /// Waits for queued file work and then hops to main so prior UI callbacks have run.
  func flush() async {
    await withCheckedContinuation { continuation in
      queue.async { DispatchQueue.main.async { continuation.resume() } }
    }
  }

  func prepareDirectory() throws {
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
  }

  func text(at url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }

  @discardableResult
  func createOwnerFile(at url: URL, contents: Data?) -> Bool {
    FileManager.default.createFile(
      atPath: url.path, contents: contents, attributes: [.posixPermissions: 0o600])
  }

  func append(_ data: Data, to url: URL) throws {
    try prepareDirectory()
    let descriptor = open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW, 0o600)
    guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    defer { try? handle.close() }
    try handle.write(contentsOf: data)
  }

  func writeAtomically(_ data: Data, to url: URL, tempPrefix: String) throws {
    try prepareDirectory()
    let temporary = directory.appendingPathComponent(".\(tempPrefix)-\(UUID().uuidString).tmp")
    let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
    guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
    defer { try? FileManager.default.removeItem(at: temporary) }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    try handle.write(contentsOf: data)
    try handle.close()
    guard rename(temporary.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
  }
}

/// Rolling on-disk diagnostics log (4 MB active + 4 MB rolled). Every access runs on one serial queue.
final class DiagnosticsFile: @unchecked Sendable {
  static let defaultRollThreshold = 4 * 1024 * 1024

  private let files: SerialFileStore
  private let fileURL: URL
  private let rolledURL: URL
  private let rollThreshold: Int
  private let formatter = ISO8601DateFormatter()
  private let now: @Sendable () -> Date
  private var handle: FileHandle?
  private var currentSize = 0
  /// Latched after a write error so a broken disk does not spam retries into dictation.
  private var failed = false

  init(
    directory: URL, rollThreshold: Int = DiagnosticsFile.defaultRollThreshold,
    now: @escaping @Sendable () -> Date = { Date() }
  ) {
    self.files = SerialFileStore(
      directory: directory, label: "com.adhishthite.tok.diagnostics-file")
    self.fileURL = directory.appendingPathComponent("diagnostics.log")
    self.rolledURL = directory.appendingPathComponent("diagnostics.1.log")
    self.rollThreshold = rollThreshold
    self.now = now
  }

  func write(_ line: String) {
    files.async { [self] in
      guard !failed else { return }
      let data = Data("\(formatter.string(from: now())) \(line)\n".utf8)
      do {
        let handle = try openHandle()
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
        currentSize += data.count
        if currentSize > rollThreshold { roll() }
      } catch { failed = true }
    }
  }

  func clear() {
    files.sync {
      closeHandle()
      for url in [fileURL, rolledURL] { try? FileManager.default.removeItem(at: url) }
      failed = false
    }
  }

  func close() { files.sync { closeHandle() } }

  func reportContents() -> String {
    files.sync {
      try? handle?.synchronize()
      return files.text(at: rolledURL) + files.text(at: fileURL)
    }
  }

  private func openHandle() throws -> FileHandle {
    if let handle { return handle }
    try files.prepareDirectory()
    if !FileManager.default.fileExists(atPath: fileURL.path) {
      guard files.createOwnerFile(at: fileURL, contents: nil) else {
        throw CocoaError(.fileWriteUnknown)
      }
    }
    let opened = try FileHandle(forWritingTo: fileURL)
    currentSize = Int(try opened.seekToEnd())
    handle = opened
    return opened
  }

  private func closeHandle() {
    try? handle?.synchronize()
    try? handle?.close()
    handle = nil
  }

  private func roll() {
    closeHandle()
    try? FileManager.default.removeItem(at: rolledURL)
    try? FileManager.default.moveItem(at: fileURL, to: rolledURL)
    _ = try? openHandle()
  }
}
