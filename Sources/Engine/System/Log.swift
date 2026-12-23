// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation
import os

final class BoundedLogBuffer {
  let lock = NSLock()
  let queue = DispatchQueue(label: "com.adhishthite.tok.log", qos: .utility)
  private var lines: [String] = []
  private var latestMeter: String?
  private var draining = false
  private var dropped = 0
  let write: (String) -> Void
  init(write: @escaping (String) -> Void) {
    self.write = write
  }
  func submit(_ text: String, meter: Bool = false, endMeter: Bool = false) {
    let bounded = String(text.prefix(8192))
    lock.lock()
    if endMeter { latestMeter = nil }
    if meter {
      latestMeter = bounded
    } else if lines.count < 128 {
      lines.append(bounded)
    } else {
      dropped += 1
    }
    let start = !draining
    draining = true
    lock.unlock()
    if start { queue.async { self.drain() } }
  }
  private func drain() {
    while true {
      guard let next = lock.withLock(take) else { return }
      write(next)
    }
  }
  private func take() -> String? {
    if !lines.isEmpty { return lines.removeFirst() }
    if let latestMeter {
      self.latestMeter = nil
      return latestMeter
    }
    if dropped > 0 {
      defer { dropped = 0 }
      return "\n[LOG] Dropped \(dropped) messages while output was busy.\n"
    }
    draining = false
    return nil
  }
  func flush(timeout: TimeInterval = 0.2) {
    let done = DispatchSemaphore(value: 0)
    queue.async { done.signal() }
    _ = done.wait(timeout: .now() + timeout)
  }
}

enum Log {
  private static let lock = NSLock()
  private static var (verbose, privacy, secret) = (true, false, "")
  private static weak var delegate: DictationEngineDelegate?
  private static let system = os.Logger(subsystem: "com.adhishthite.tok", category: "engine")
  private static let writer = BoundedLogBuffer { line in
    let sink = lock.withLock { delegate }
    system.debug("\(line, privacy: .private)")
    sink?.engineDidEmit(.diagnostic(line))
  }
  static var isVerbose: Bool {
    get { lock.withLock { verbose } }
    set { lock.withLock { verbose = newValue } }
  }
  static func configure(delegate: DictationEngineDelegate?, apiKey: String, privacyMode: Bool) {
    lock.withLock { (self.delegate, secret, privacy) = (delegate, apiKey, privacyMode) }
  }
  static func raw(_ message: String) { submit(message, key: lock.withLock { secret }) }
  private static func submit(_ line: String, key: String, meter: Bool = false) {
    writer.submit(
      key.isEmpty ? line : line.replacingOccurrences(of: key, with: "[redacted]"), meter: meter)
  }
  static func flush(timeout: TimeInterval = 2) { writer.flush(timeout: timeout) }
  static func info(_ tag: String, _ message: String) { raw("[\(tag)] \(message)") }
  static func success(_ tag: String, _ message: String) { info(tag, message) }
  static func warn(_ tag: String, _ message: String) { raw("[WARNING] [\(tag)] \(message)") }
  static func error(_ tag: String, _ message: String) { raw("[ERROR] [\(tag)] \(message)") }
  static func debug(_ tag: String, _ message: @autoclosure () -> String) {
    if isVerbose { raw("[DEBUG] [\(tag)] \(message())") }
  }
  static func meter(_ message: @autoclosure () -> String) {
    let (enabled, key) = lock.withLock { (verbose && !privacy, secret) }
    if enabled { submit(message(), key: key, meter: true) }
  }
  static func endMeter() { writer.submit("", endMeter: true) }
}
