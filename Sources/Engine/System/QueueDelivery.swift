// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Coalesces values onto one target queue. The newest value wins and at most one hop is in
/// flight, so a fast producer cannot flood the consumer.
class QueueDelivery<Value> {
  private let lock = NSLock()
  private var latest: Value?
  let queue: DispatchQueue
  private let consume: (Value) -> Void
  init(queue: DispatchQueue, _ consume: @escaping (Value) -> Void) {
    (self.queue, self.consume) = (queue, consume)
  }
  func submit(_ value: Value) {
    let start = lock.withLock {
      defer { latest = .some(value) }
      return latest == nil
    }
    guard start else { return }
    queue.async {
      let next = self.lock.withLock {
        defer { self.latest = nil }
        return self.latest
      }
      if let next { self.consume(next) }
    }
  }
}

/// QueueDelivery bound to the main queue, for consumers that own main-thread state.
final class MainQueueDelivery<Value>: QueueDelivery<Value> {
  init(_ consume: @escaping (Value) -> Void) { super.init(queue: .main, consume) }
}
