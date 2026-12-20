// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

enum ClipboardReadiness { case ready, unavailable, timedOut }

final class ClipboardPreparation<Contents> {
  struct Snapshot {
    let version: Int
    let contents: Contents
    let expiresAt: DispatchTime
  }
  let queue: DispatchQueue
  private let lifetime: TimeInterval
  private let version: () -> Int
  private let read: () -> Contents?
  private let isRestorable: (Contents) -> Bool
  private let isCacheable: (Contents) -> Bool
  private let lock = NSLock()
  private var prepared: Snapshot?
  private var request: UUID?
  private var waiters: [UUID: (ClipboardReadiness) -> Void] = [:]
  init(
    version: @escaping () -> Int, read: @escaping () -> Contents?,
    queue: DispatchQueue = DispatchQueue(label: "tok.clipboard", qos: .userInitiated),
    lifetime: TimeInterval = 60, isRestorable: @escaping (Contents) -> Bool = { _ in true },
    isCacheable: @escaping (Contents) -> Bool = { _ in true }
  ) {
    self.lifetime = lifetime
    self.version = version
    self.read = read
    self.queue = queue
    self.isRestorable = isRestorable
    self.isCacheable = isCacheable
  }
  func hasReadySnapshot() -> Bool {
    guard let cached = lock.withLock({ prepared }) else { return false }
    return cached.expiresAt > .now() && cached.version == version() && isRestorable(cached.contents)
  }
  func prepare() { load(waiter: nil) }
  func invalidateIfStale() { replace(nil, unless: version()) }
  func discard() { replace(nil) }
  // Publish the original under the temporary paste or restored version. An earlier
  // in-flight read must never replace it with the temporary transcript.
  func reuse(_ contents: Contents, version: Int) {
    replace(snapshot(version: version, contents: contents))
  }
  private func snapshot(version: Int, contents: Contents) -> Snapshot {
    Snapshot(version: version, contents: contents, expiresAt: .now() + lifetime)
  }
  private func replace(_ snapshot: Snapshot?, unless current: Int? = nil) {
    let cacheable = snapshot.map { isCacheable($0.contents) } ?? false
    lock.lock()
    if let current, prepared?.version == current { return lock.unlock() }
    finish(snapshot, cacheable: cacheable, fromPasteQueue: snapshot != nil)
  }
  func take() -> Snapshot? {
    lock.lock()
    let snapshot = prepared
    prepared = nil
    lock.unlock()
    guard let snapshot, snapshot.expiresAt > .now(), snapshot.version == version() else {
      return nil
    }
    return isRestorable(snapshot.contents) ? snapshot : nil
  }
  func awaitPrepared(timeout: Double, completion: @escaping (ClipboardReadiness) -> Void) {
    let id = UUID()
    guard load(waiter: (id, completion)) else { return }
    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + max(0, timeout)) {
      let callback = self.lock.withLock { self.waiters.removeValue(forKey: id) }
      callback?(.timedOut)
    }
  }
  @discardableResult
  private func load(waiter: (UUID, (ClipboardReadiness) -> Void)?) -> Bool {
    let current = version()
    lock.lock()
    if let prepared, prepared.expiresAt > .now(), prepared.version == current {
      lock.unlock()
      waiter?.1(isRestorable(prepared.contents) ? .ready : .unavailable)
      return false
    }
    prepared = nil
    if let (id, callback) = waiter { waiters[id] = callback }
    let start = request == nil
    if start || waiter == nil { request = UUID() }
    lock.unlock()
    if start { queue.async { self.run() } }
    return true
  }
  private func run() {
    lock.lock()
    while let token = request {
      lock.unlock()
      let before = version()
      let contents = read()
      let stable = before == version()
      let nextSnapshot: Snapshot?
      if stable, let contents {
        nextSnapshot = snapshot(version: before, contents: contents)
      } else {
        nextSnapshot = nil
      }
      let cacheable = nextSnapshot.map { isCacheable($0.contents) } ?? false
      lock.lock()
      guard token == request, stable || waiters.isEmpty else { continue }
      return finish(nextSnapshot, cacheable: cacheable)
    }
    lock.unlock()
  }
  // Consumes the lock. A callback may request another snapshot.
  private func finish(_ snapshot: Snapshot?, cacheable: Bool, fromPasteQueue: Bool = false) {
    request = nil
    let cached: Snapshot?
    if cacheable { cached = snapshot } else { cached = nil }
    prepared = cached
    let callbacks = waiters.values
    waiters.removeAll()
    lock.unlock()
    // Evict even when the clipboard is idle. The timer must not retain the contents.
    if let deadline = cached?.expiresAt {
      DispatchQueue.global(qos: .utility).asyncAfter(deadline: deadline) { [weak self] in
        guard let self else { return }
        self.lock.withLock {
          if self.prepared?.expiresAt == deadline { self.prepared = nil }
        }
      }
    }
    let ready = snapshot.map { isRestorable($0.contents) } ?? false
    guard !callbacks.isEmpty else { return }
    let notify = { for callback in callbacks { callback(ready ? .ready : .unavailable) } }
    if fromPasteQueue { return DispatchQueue.global().async { notify() } }
    notify()
  }
}
