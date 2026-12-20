// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

@testable import TokEngine

/// Stands in for the whole clipboard route and lists every call that would have touched it.
final class ClipboardDeliveryRecorder: @unchecked Sendable {
  private let lock = NSLock()
  private var recorded: [String] = []
  var snapshotReady = ClipboardReadiness.ready
  /// Runs while the engine waits for the snapshot.
  var onAwait: (() -> Void)?

  var calls: [String] {
    lock.lock()
    defer { lock.unlock() }
    return recorded
  }

  private func record(_ call: String) {
    lock.lock()
    recorded.append(call)
    lock.unlock()
  }

  var delivery: ClipboardDelivery {
    ClipboardDelivery(
      prepare: { self.record("prepare") },
      awaitPrepared: { completion in
        self.record("await")
        self.onAwait?()
        completion(self.snapshotReady)
      },
      paste: { text, restore, _, appendSpace, shouldDispatch in
        let decision = shouldDispatch()
        let allowed = decision == .paste
        self.record("paste:\(text) restore=\(restore) space=\(appendSpace) allowed=\(allowed)")
        return TextInjector.InjectionResult(
          outcome: allowed ? .dispatched : (decision == .cancel ? .dispatchCancelled : .copied),
          latencyMs: 1)
      },
      copyOnly: { text, _, _, decision in
        guard decision() == .copy else {
          return TextInjector.InjectionResult(outcome: .dispatchCancelled, latencyMs: 1)
        }
        self.record("copy:\(text)")
        return TextInjector.InjectionResult(outcome: .copied, latencyMs: 1)
      })
  }
}
