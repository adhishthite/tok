// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AudioToolbox
import Foundation

/// Owns the microphone recovery state machine and hardware calls on one serial queue.
/// Callers receive callbacks on main and never wait synchronously for hardware.
final class MicrophoneLifecycle: @unchecked Sendable {
  let queue = DispatchQueue(label: "com.adhishthite.tok.microphone", qos: .userInitiated)
  private let lock = NSLock()
  private let controller: MicRecoveryController
  private var epoch: UInt64 = 0, config: UInt64 = 0
  private var active: (epoch: UInt64, config: UInt64) = (0, 0)  // Hardware queue only.
  private var bufferTime: TimeInterval?
  init(
    rebuild: @escaping () -> Bool, stop: @escaping () -> Void, running: @escaping () -> Bool,
    interrupted: @escaping (String) -> Void
  ) {
    controller = MicRecoveryController(
      rebuild: rebuild, stop: stop, running: running, interrupted: interrupted,
      schedule: { [queue] delay, action in
        queue.asyncAfter(deadline: .now() + delay, execute: action)
      })
    controller.cancellableSchedule = { [queue] delay, action in
      let item = DispatchWorkItem(block: action)
      queue.asyncAfter(deadline: .now() + delay, execute: item)
      return { item.cancel() }
    }
    controller.stop = { [unowned self] in
      stop()
      publishHealth(nil)
    }
    controller.interrupted = { [unowned self] reason in
      publishHealth(nil)
      let token = active.epoch
      DispatchQueue.main.async { [weak self] in if self?.current == token { interrupted(reason) } }
    }
  }
  var healthy: Bool {
    guard let time = lock.withLock({ bufferTime }) else { return false }
    return ProcessInfo.processInfo.systemUptime - time < MicRecoveryController.freshnessWindow
  }
  var generation: UInt64 {
    dispatchPrecondition(condition: .onQueue(queue))
    return controller.generation
  }
  private var current: UInt64 { lock.withLock { epoch } }
  private func invalidate(configuration: Bool = false) -> UInt64 {
    lock.withLock {
      bufferTime = nil
      if configuration { config &+= 1 } else { epoch &+= 1 }
      return configuration ? config : epoch
    }
  }
  private func publishHealth(_ time: TimeInterval?) {
    lock.withLock { if active == (epoch, config) { bufferTime = time } }
  }
  func start() {
    queue.async { [self, token = current] in
      guard current == token else { return }
      active.epoch = token
      controller.start()
    }
  }
  func ensureReady(_ completion: @escaping (Bool) -> Void) {
    if healthy {
      if Thread.isMainThread {
        completion(true)
      } else {
        DispatchQueue.main.async { completion(true) }
      }
      return
    }
    queue.async { [self, token = current] in
      guard current == token else { return DispatchQueue.main.async { completion(false) } }
      active.epoch = token
      controller.ensureReady { [weak self] ready in
        guard let self else { return }
        publishHealth(ready ? controller.lastBuffer : nil)
        DispatchQueue.main.async { completion(ready && self.current == token) }
      }
    }
  }
  func cancelPendingReadiness() {
    _ = invalidate()
    queue.async { [self] in controller.cancelPendingReadiness() }
  }
  func suspend(completion: @escaping () -> Void = {}) {
    let token = invalidate()
    queue.async { [self] in
      active.epoch = token
      controller.suspend()
      DispatchQueue.main.async { if self.current == token { completion() } }
    }
  }
  func configurationChanged() {
    // Clear cached health before the hardware queue can be stalled by a rebuild.
    let version = invalidate(configuration: true)
    queue.async { [self] in
      if lock.withLock({ config == version }) { active.config = version }
      controller.configurationChanged()
    }
  }
  func receivedBuffer(generation: UInt64, at time: TimeInterval) {
    queue.async { [self] in receivedBufferOnQueue(generation: generation, at: time) }
  }
  func receivedBufferOnQueue(generation: UInt64, at time: TimeInterval) {
    dispatchPrecondition(condition: .onQueue(queue))
    controller.receivedBuffer(generation: generation, at: time)
    publishHealth(controller.healthy ? controller.lastBuffer : nil)
  }
}

/// Recovery state machine with a single deadline-based stale-check timer armed only while
/// running, avoiding steady 4 Hz polling while healthy and waking right at the expiry window.
final class MicRecoveryController {
  static let freshnessWindow: TimeInterval = 0.75
  static let failedRebuildRetryDelay: TimeInterval = 0.25
  static let configDebounceDelay: TimeInterval = 0.1
  var rebuild: () -> Bool
  var stop: () -> Void
  var running: () -> Bool
  var interrupted: (String) -> Void
  var clock: () -> TimeInterval
  var schedule: (Double, @escaping () -> Void) -> Void
  var cancellableSchedule: ((Double, @escaping () -> Void) -> () -> Void)?
  private(set) var desiredRunning = false
  private(set) var ready = false
  private(set) var generation: UInt64 = 0
  private var attempt = 0
  private var startedAt: TimeInterval = 0
  private(set) var lastBuffer: TimeInterval?
  private var waiting: [(Bool) -> Void] = []
  private var configurationPending = false
  private var checkToken: UInt64 = 0
  private var cancelScheduledCheck: (() -> Void)?
  init(
    rebuild: @escaping () -> Bool, stop: @escaping () -> Void, running: @escaping () -> Bool,
    interrupted: @escaping (String) -> Void,
    clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
    schedule: @escaping (Double, @escaping () -> Void) -> Void = { delay, action in
      DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: action)
    }
  ) {
    (self.rebuild, self.stop, self.running) = (rebuild, stop, running)
    (self.interrupted, self.clock, self.schedule) = (interrupted, clock, schedule)
  }
  var healthy: Bool {
    ready && running() && lastBuffer.map { clock() - $0 < Self.freshnessWindow } == true
  }
  @discardableResult func start() -> Bool {
    desiredRunning = true
    attempt = 0
    return restart()
  }
  func ensureReady(_ completion: @escaping (Bool) -> Void) {
    if healthy { return completion(true) }
    waiting.append(completion)
    if !configurationPending && (!desiredRunning || attempt == 0 || attempt >= 3) { _ = start() }
  }
  func cancelPendingReadiness() { complete(false) }
  func suspend() {
    (desiredRunning, ready, attempt, configurationPending) = (false, false, 0, false)
    generation &+= 1
    cancelCheck()
    stop()
    complete(false)
  }
  func configurationChanged() {
    interrupted("Microphone configuration changed")
    guard desiredRunning else {
      cancelCheck()
      stop()
      ready = false
      return
    }
    // Notifications produced during a rebuild share its existing bounded retry budget.
    guard !configurationPending, ready || attempt == 0 else { return }
    if attempt >= 3 {
      generation &+= 1
      return fail()
    }
    cancelCheck()
    ready = false
    configurationPending = true
    let token = generation
    schedule(Self.configDebounceDelay) { [weak self] in
      guard let self, self.desiredRunning, self.generation == token else { return }
      self.configurationPending = false
      _ = self.restart()
    }
  }
  func receivedBuffer(generation expected: UInt64, at time: TimeInterval) {
    guard desiredRunning, !configurationPending, generation == expected, running(),
      clock() - time < Self.freshnessWindow
    else { return }
    lastBuffer = time
    ready = true
    if clock() - startedAt >= 1 { attempt = 0 }
    complete(true)
  }
  @discardableResult private func restart() -> Bool {
    configurationPending = false
    generation &+= 1
    let token = generation
    (ready, lastBuffer) = (false, nil)
    attempt += 1
    startedAt = clock()
    cancelCheck()
    stop()
    let started = rebuild()
    let delay = started ? Self.freshnessWindow : Self.failedRebuildRetryDelay
    scheduleCheck(generation: token, after: delay)
    return started
  }
  func check(generation expected: UInt64) {
    guard desiredRunning, !configurationPending, generation == expected else { return }
    let now = clock()
    if healthy {
      if now - startedAt >= 1 { attempt = 0 }
      let remaining = (lastBuffer ?? now) + Self.freshnessWindow - now
      scheduleCheck(generation: expected, after: max(0.01, remaining))
      return
    }
    if running(), !ready, now - startedAt < Self.freshnessWindow {
      scheduleCheck(generation: expected, after: Self.freshnessWindow - (now - startedAt))
      return
    }
    interrupted("Microphone stopped delivering audio")
    if attempt < 3 { restart() } else { fail() }
  }
  private func fail() {
    ready = false
    cancelCheck()
    stop()
    complete(false)
  }
  private func scheduleCheck(generation expected: UInt64, after delay: Double) {
    cancelCheck()
    checkToken &+= 1
    let token = checkToken
    let action: () -> Void = { [weak self] in
      guard let self, self.checkToken == token else { return }
      self.cancelScheduledCheck = nil
      self.check(generation: expected)
    }
    let clamped = max(0, delay)
    if let cancellableSchedule {
      cancelScheduledCheck = cancellableSchedule(clamped, action)
    } else {
      schedule(clamped, action)
    }
  }
  private func cancelCheck() {
    checkToken &+= 1
    cancelScheduledCheck?()
    cancelScheduledCheck = nil
  }
  private func complete(_ success: Bool) {
    let callbacks = waiting
    waiting.removeAll()
    for callback in callbacks { callback(success) }
  }
}

public struct MicrophoneStartupMeasurement: Sendable {
  public let readinessMilliseconds: Double
  public let synchronousSetupMilliseconds: Double
}

public struct MicrophonePreparationMeasurement: Sendable {
  public let milliseconds: Double
  public let engineRunning: Bool
  public let audioUnitStatus: Int32
  public let audioUnitRunning: UInt32
}

public enum MicrophoneProbe {
  @MainActor public static func measure(prepareInput: Bool = false) async throws -> (
    startup: [MicrophoneStartupMeasurement], preparation: MicrophonePreparationMeasurement?
  ) {
    let audio = AudioCaptureEngine(preRollMs: 0)
    guard audio.setup(startImmediately: false) else {
      throw NSError(domain: "Tok.MicrophoneProbe", code: 1)
    }
    defer { audio.stopEngine() }
    let preparation: MicrophonePreparationMeasurement? =
      prepareInput
      ? await withCheckedContinuation { continuation in
        audio.prepareInput { continuation.resume(returning: $0) }
      } : nil
    var measurements: [MicrophoneStartupMeasurement] = []
    for _ in 0..<3 {
      try Task.checkCancellation()
      let start = ProcessInfo.processInfo.systemUptime
      var synchronousMilliseconds = 0.0
      let ready = await withCheckedContinuation { continuation in
        audio.ensureReady { continuation.resume(returning: $0) }
        synchronousMilliseconds = (ProcessInfo.processInfo.systemUptime - start) * 1000
      }
      guard ready else { throw NSError(domain: "Tok.MicrophoneProbe", code: 2) }
      measurements.append(
        MicrophoneStartupMeasurement(
          readinessMilliseconds: (ProcessInfo.processInfo.systemUptime - start) * 1000,
          synchronousSetupMilliseconds: synchronousMilliseconds))
      audio.suspendEngine()
      try await Task.sleep(nanoseconds: 200_000_000)
    }
    return (measurements, preparation)
  }
}
