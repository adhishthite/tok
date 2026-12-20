// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import Foundation

final class KeyPressDispatcher {
  typealias Scheduler = (_ delay: TimeInterval, _ work: @escaping () -> Void) -> Void

  static let defaultKeyHoldDuration: TimeInterval = 0.010
  private static let pasteVirtualKey: CGKeyCode = 0x09
  private static let leftCommandVirtualKey: CGKeyCode = 0x37
  private static let rightCommandVirtualKey: CGKeyCode = 0x36

  let queue: DispatchQueue
  let keyHoldDuration: TimeInterval

  private let lock = NSLock()
  private let schedule: Scheduler
  private let isModifierPhysicallyHeld: () -> Bool
  private let defaultPostKeyDown: () -> Bool
  private let defaultPostKeyUp: () -> Void
  private let defaultPostModifierRelease: () -> Void
  private var active: PendingDispatch?
  private var pending: [PendingDispatch] = []

  init(
    queue: DispatchQueue = DispatchQueue(
      label: "com.adhishthite.tok.keypress", qos: .userInteractive),
    keyHoldDuration: TimeInterval = KeyPressDispatcher.defaultKeyHoldDuration,
    schedule: Scheduler? = nil,
    isModifierPhysicallyHeld: @escaping () -> Bool = KeyPressDispatcher.isCommandPhysicallyHeld,
    postKeyDown: @escaping () -> Bool = { false },
    postKeyUp: @escaping () -> Void = {},
    postModifierRelease: @escaping () -> Void = {}
  ) {
    self.queue = queue
    self.keyHoldDuration = max(0, keyHoldDuration)
    if let schedule = schedule {
      self.schedule = schedule
    } else {
      self.schedule = { delay, work in
        queue.asyncAfter(deadline: .now() + max(0, delay), execute: work)
      }
    }
    self.isModifierPhysicallyHeld = isModifierPhysicallyHeld
    self.defaultPostKeyDown = postKeyDown
    self.defaultPostKeyUp = postKeyUp
    self.defaultPostModifierRelease = postModifierRelease
  }

  static func isCommandPhysicallyHeld() -> Bool {
    CGEventSource.keyState(.hidSystemState, key: leftCommandVirtualKey)
      || CGEventSource.keyState(.hidSystemState, key: rightCommandVirtualKey)
  }

  static func pasteEvents(source: CGEventSource) -> (CGEvent, CGEvent)? {
    source.localEventsSuppressionInterval = 0
    guard
      let keyDown = CGEvent(
        keyboardEventSource: source, virtualKey: pasteVirtualKey, keyDown: true),
      let keyUp = CGEvent(
        keyboardEventSource: source, virtualKey: pasteVirtualKey, keyDown: false)
    else { return nil }
    keyDown.setIntegerValueField(.eventSourceUserData, value: TextInjector.syntheticEventMarker)
    keyUp.setIntegerValueField(.eventSourceUserData, value: TextInjector.syntheticEventMarker)
    keyDown.flags = .maskCommand
    keyUp.flags = .maskCommand
    return (keyDown, keyUp)
  }

  static func modifierReleaseEvent(source: CGEventSource) -> CGEvent? {
    source.localEventsSuppressionInterval = 0
    guard
      let event = CGEvent(
        keyboardEventSource: source, virtualKey: leftCommandVirtualKey, keyDown: false)
    else { return nil }
    event.type = .flagsChanged
    event.flags = []
    event.setIntegerValueField(.eventSourceUserData, value: TextInjector.syntheticEventMarker)
    return event
  }

  @discardableResult
  func dispatchPaste(
    syntheticModifierDown: Bool = false,
    shouldPost: @escaping () -> Bool = { true },
    completion: @escaping (Outcome) -> Void
  ) -> UUID {
    enqueue(
      syntheticModifierDown: syntheticModifierDown,
      shouldPost: shouldPost,
      postKeyDown: defaultPostKeyDown,
      postKeyUp: defaultPostKeyUp,
      postModifierRelease: defaultPostModifierRelease,
      completion: completion
    )
  }

  @discardableResult
  func dispatch(
    keyDown: CGEvent,
    keyUp: CGEvent,
    syntheticModifierDown: Bool = false,
    modifierRelease: CGEvent? = nil,
    shouldPost: @escaping () -> Bool = { true },
    completion: @escaping (Outcome) -> Void
  ) -> UUID {
    enqueue(
      syntheticModifierDown: syntheticModifierDown,
      shouldPost: shouldPost,
      postKeyDown: {
        keyDown.post(tap: .cghidEventTap)
        return true
      },
      postKeyUp: {
        keyUp.post(tap: .cghidEventTap)
      },
      postModifierRelease: {
        modifierRelease?.post(tap: .cghidEventTap)
      },
      completion: completion
    )
  }

  func cancel(_ token: UUID) {
    var pendingToCancel: PendingDispatch?
    var activeToRelease: PendingDispatch?
    lock.lock()
    if let index = pending.firstIndex(where: { $0.id == token }) {
      pendingToCancel = pending.remove(at: index)
    } else if var current = active, current.id == token {
      current.cancelled = true
      if current.phase == .keyDownSent {
        current.phase = .finishing
        active = current
        activeToRelease = current
      } else {
        active = current
      }
    }
    lock.unlock()

    if let cancelled = pendingToCancel {
      cancelled.completion(.cancelled)
    }
    if let activeToRelease = activeToRelease {
      // Keep all key IPC on the dedicated serial queue.
      queue.async {
        self.finishAfterKeyDown(activeToRelease, outcome: .cancelled, releaseModifier: true)
      }
    }
  }

  func cancelAll() {
    var pendingToCancel: [PendingDispatch] = []
    var activeToRelease: PendingDispatch?
    lock.lock()
    pendingToCancel = pending
    pending.removeAll()
    if var current = active {
      current.cancelled = true
      if current.phase == .keyDownSent {
        current.phase = .finishing
        active = current
        activeToRelease = current
      } else {
        active = current
      }
    }
    lock.unlock()

    for entry in pendingToCancel {
      entry.completion(.cancelled)
    }
    if let activeToRelease = activeToRelease {
      // Keep all key IPC on the dedicated serial queue.
      queue.async {
        self.finishAfterKeyDown(activeToRelease, outcome: .cancelled, releaseModifier: true)
      }
    }
  }

  private func enqueue(
    syntheticModifierDown: Bool,
    shouldPost: @escaping () -> Bool,
    postKeyDown: @escaping () -> Bool,
    postKeyUp: @escaping () -> Void,
    postModifierRelease: @escaping () -> Void,
    completion: @escaping (Outcome) -> Void
  ) -> UUID {
    let entry = PendingDispatch(
      id: UUID(),
      phase: .pending,
      cancelled: false,
      syntheticModifierDown: syntheticModifierDown,
      shouldPost: shouldPost,
      postKeyDown: postKeyDown,
      postKeyUp: postKeyUp,
      postModifierRelease: postModifierRelease,
      completion: completion
    )
    lock.lock()
    pending.append(entry)
    let shouldStart = active == nil
    lock.unlock()
    if shouldStart {
      queue.async { self.pumpNext() }
    }
    return entry.id
  }

  private func pumpNext() {
    lock.lock()
    guard active == nil, !pending.isEmpty else {
      lock.unlock()
      return
    }
    var entry = pending.removeFirst()
    if entry.cancelled {
      let shouldPump = !pending.isEmpty
      lock.unlock()
      entry.completion(.cancelled)
      if shouldPump {
        queue.async { self.pumpNext() }
      }
      return
    }
    entry.phase = .sendingKeyDown
    active = entry
    lock.unlock()

    // Revalidate pre-post guards (for example clipboard changeCount) outside lock on the serial queue.
    if !entry.shouldPost() {
      lock.lock()
      if active?.id == entry.id { active = nil }
      let shouldPump = !pending.isEmpty
      lock.unlock()
      entry.completion(.cancelled)
      if shouldPump {
        queue.async { self.pumpNext() }
      }
      return
    }

    lock.lock()
    guard let beforePost = active, beforePost.id == entry.id else {
      lock.unlock()
      return
    }
    if beforePost.cancelled {
      active = nil
      let shouldPump = !pending.isEmpty
      lock.unlock()
      beforePost.completion(.cancelled)
      if shouldPump {
        queue.async { self.pumpNext() }
      }
      return
    }
    lock.unlock()

    // Never hold lock across key event IPC.
    let sent = entry.postKeyDown()

    lock.lock()
    guard var current = active, current.id == entry.id else {
      lock.unlock()
      return
    }
    if !sent {
      active = nil
      let shouldPump = !pending.isEmpty
      lock.unlock()
      current.completion(.failed)
      if shouldPump {
        queue.async { self.pumpNext() }
      }
      return
    }
    if current.cancelled {
      current.phase = .finishing
      active = current
      lock.unlock()
      finishAfterKeyDown(current, outcome: .cancelled, releaseModifier: true)
      return
    }
    current.phase = .keyDownSent
    active = current
    let token = current.id
    lock.unlock()

    // Never hold lock across async scheduling or delay.
    schedule(keyHoldDuration) { [weak self] in
      self?.timerFired(for: token)
    }
  }

  private func timerFired(for token: UUID) {
    lock.lock()
    guard var current = active, current.id == token, current.phase == .keyDownSent else {
      lock.unlock()
      return
    }
    current.phase = .finishing
    let cancelled = current.cancelled
    active = current
    lock.unlock()

    queue.async {
      self.finishAfterKeyDown(
        current, outcome: cancelled ? .cancelled : .dispatched, releaseModifier: cancelled)
    }
  }

  private func finishAfterKeyDown(
    _ entry: PendingDispatch, outcome: Outcome, releaseModifier: Bool
  ) {
    // Always balance key-up on the dedicated serial queue outside lock.
    entry.postKeyUp()
    // Only release a synthetic modifier if one was posted and the key is not physically held.
    if releaseModifier && entry.syntheticModifierDown && !isModifierPhysicallyHeld() {
      entry.postModifierRelease()
    }

    lock.lock()
    if active?.id == entry.id {
      active = nil
    }
    let shouldPump = !pending.isEmpty
    lock.unlock()

    entry.completion(outcome)
    if shouldPump {
      queue.async { self.pumpNext() }
    }
  }
}
