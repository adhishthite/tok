// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AVFoundation
import AppKit
import AudioToolbox
import Carbon
import CoreAudio
import Foundation
import IOKit
import Network
import SQLite3

final class ClipboardPreparation<Contents> {

  let lock = NSLock()
  let queue: DispatchQueue
  let version: () -> Int
  let read: () -> Contents?
  private let isRestorable: (Contents) -> Bool
  var generation: UInt64 = 0
  private var requested = false
  var running = false
  private var reading = false
  private var readingGeneration: UInt64 = 0
  var prepared: Snapshot?
  var waiters: [UUID: (ClipboardReadiness) -> Void] = [:]

  init(
    version: @escaping () -> Int,
    read: @escaping () -> Contents?,
    queue: DispatchQueue = DispatchQueue(
      label: "com.adhishthite.tok.clipboard", qos: .userInitiated),
    isRestorable: @escaping (Contents) -> Bool = { _ in true }
  ) {
    self.version = version
    self.read = read
    self.queue = queue
    self.isRestorable = isRestorable
  }

  func prepare() {
    lock.lock()
    generation &+= 1
    prepared = nil
    requested = true
    let start = !running
    running = true
    lock.unlock()
    if start { queue.async { self.run() } }
  }

  func discard() {
    lock.lock()
    generation &+= 1
    requested = false
    prepared = nil
    let callbacks = Array(waiters.values)
    waiters.removeAll()
    lock.unlock()
    for callback in callbacks { callback(.unavailable) }
  }

  func take() -> Snapshot? {
    let currentVersion = version()
    lock.lock()
    let snapshot = prepared
    prepared = nil
    generation &+= 1
    requested = false
    lock.unlock()
    guard let snapshot = snapshot, snapshot.version == currentVersion,
      isRestorable(snapshot.contents)
    else { return nil }
    return snapshot
  }

  func awaitPrepared(timeout: Double, completion: @escaping (ClipboardReadiness) -> Void) {
    let currentVersion = version()
    let id = UUID()
    lock.lock()
    let cached = prepared?.version == currentVersion ? prepared : nil
    let alreadyEvaluated = cached != nil
    if !alreadyEvaluated { waiters[id] = completion }
    let start = !alreadyEvaluated && !running
    if !alreadyEvaluated && (!reading || readingGeneration != generation) && !requested {
      generation &+= 1
      prepared = nil
      requested = true
    }
    if start { running = true }
    lock.unlock()
    if let cached = cached {
      completion(isRestorable(cached.contents) ? .ready : .unavailable)
      return
    }
    if start { queue.async { self.run() } }
    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + max(0, timeout)) {
      self.lock.lock()
      let callback = self.waiters.removeValue(forKey: id)
      self.lock.unlock()
      callback?(.timedOut)
    }
  }

  func run() {
    while true {
      lock.lock()
      guard requested else {
        running = false
        lock.unlock()
        return
      }
      requested = false
      reading = true
      let token = generation
      readingGeneration = token
      lock.unlock()
      let before = version()
      let contents = read()
      let after = version()
      lock.lock()
      reading = false
      let current = token == generation
      var stored: Contents?
      if current, before == after, let contents = contents {
        prepared = Snapshot(version: before, contents: contents)
        stored = contents
      }
      // Retry a concurrent user copy only while a bounded waiter still needs a snapshot.
      let retry = current && before != after && !waiters.isEmpty
      if retry { requested = true }
      let callbacks = current && !retry ? Array(waiters.values) : []
      if current && !retry { waiters.removeAll() }
      lock.unlock()
      let ready = stored.map(isRestorable) ?? false
      for callback in callbacks { callback(ready ? .ready : .unavailable) }
    }
  }
}
