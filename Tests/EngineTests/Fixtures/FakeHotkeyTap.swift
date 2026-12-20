// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import Foundation

@testable import TokEngine

/// Stands in for the system event tap, so no test ever observes a real keystroke. Events are
/// sent through the run loop of the thread that created it, like real ones.
final class FakeHotkeyTap: HotkeyTap {
  let mask: CGEventMask
  private let handler: (CGEventType, CGEvent) -> Void
  private let runLoop: CFRunLoop = CFRunLoopGetCurrent()
  private let creator = Thread.current
  private let lock = NSLock()
  private var enabled = false
  private var invalidated = false
  private var wrongThreadCalls = 0

  init(mask: CGEventMask, handler: @escaping (CGEventType, CGEvent) -> Void) {
    self.mask = mask
    self.handler = handler
  }

  func setEnabled(_ enabled: Bool) { update { self.enabled = enabled } }
  func invalidate() { update { invalidated = true } }

  private func update(_ change: () -> Void) {
    lock.lock()
    if Thread.current !== creator { wrongThreadCalls += 1 }
    change()
    lock.unlock()
  }

  var isEnabled: Bool { read { enabled } }
  var isInvalidated: Bool { read { invalidated } }
  var callsFromOtherThreads: Int { read { wrongThreadCalls } }

  private func read<Value>(_ value: () -> Value) -> Value {
    lock.lock()
    defer { lock.unlock() }
    return value()
  }

  /// Returns once the hotkey thread has run everything asked of it so far, then `action`.
  @discardableResult
  func onHotkeyThread(_ action: @escaping () -> Void = {}) -> Bool {
    let done = DispatchSemaphore(value: 0)
    CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) {
      action()
      done.signal()
    }
    CFRunLoopWakeUp(runLoop)
    return done.wait(timeout: .now() + 5) == .success
  }

  /// macOS turns the tap off, then tells the callback.
  func timeOut(_ event: CGEvent) {
    onHotkeyThread { [self] in
      setEnabled(false)
      handler(.tapDisabledByTimeout, event)
    }
  }

  /// Delivers an event if this tap is on and subscribed to it, as macOS would.
  func send(_ type: CGEventType, _ event: CGEvent) {
    onHotkeyThread { [self] in
      guard isEnabled, mask & (CGEventMask(1) << CGEventMask(type.rawValue)) != 0 else { return }
      handler(type, event)
    }
  }
}
