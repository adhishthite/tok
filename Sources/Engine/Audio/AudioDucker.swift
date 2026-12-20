// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import CoreAudio
import Foundation
import Synchronization

/// Ducks and restores default output volume asynchronously on a dedicated serial queue so
/// CoreAudio HAL calls never block main or `sessionQueue`.
final class AudioDucker: @unchecked Sendable {
  struct ElementLevel {
    let element: AudioObjectPropertyElement
    /// `applied` is the level the hardware settled on, which a stepped output rounds.
    let original, applied: Float32
  }

  struct DuckedState {
    let deviceID: AudioDeviceID
    let levels: [ElementLevel]
  }

  struct HAL {
    var defaultOutputDevice: () -> AudioDeviceID?
    var volumeElements: (AudioDeviceID) -> [AudioObjectPropertyElement]?
    var readVolume: (AudioDeviceID, AudioObjectPropertyElement) -> Float32?
    var writeVolume: (AudioDeviceID, AudioObjectPropertyElement, Float32) -> Bool
    static let system = HAL(
      defaultOutputDevice: { defaultAudioDevice(kAudioHardwarePropertyDefaultOutputDevice) },
      volumeElements: { device in
        func settable(_ element: UInt32) -> Bool {
          var address = volume(element)
          var writable: DarwinBoolean = false
          return AudioObjectHasProperty(device, &address)
            && AudioObjectIsPropertySettable(device, &address, &writable) == noErr
            && writable.boolValue
        }
        if settable(0) { return [0] }
        let channels = [UInt32(1), 2].filter(settable)
        return channels.isEmpty ? nil : channels
      }, readVolume: { audioProperty($0, volume($1), Float32(0)) },
      writeVolume: { device, element, level in
        var address = volume(element)
        var value = level
        let size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectSetPropertyData(device, &address, 0, nil, size, &value) == noErr
      })
    private static func volume(_ element: UInt32) -> AudioObjectPropertyAddress {
      .init(
        mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioDevicePropertyScopeOutput,
        mElement: element)
    }
  }
  static let shared = AudioDucker()
  /// Below one step of a 64-step output, so one press of a volume key still reads as a change.
  private static let userChangeTolerance: Float32 = 0.015
  private let queue = DispatchQueue(label: "com.adhishthite.tok.ducker", qos: .userInitiated)
  private let hal: HAL
  private let confirmationDelay: TimeInterval
  private let ducked = Atomic<Bool>(false)
  private let generation = Atomic<UInt64>(0)
  // Confined to `queue`.
  private var state: DuckedState?
  var isDucked: Bool { ducked.load(ordering: .acquiring) }
  init(hal: HAL = .system, confirmationDelay: TimeInterval = 0.025) {
    self.hal = hal
    self.confirmationDelay = max(0, confirmationDelay)
  }
  func duck(toFraction fraction: Float) {
    let token = generation.load(ordering: .acquiring)
    queue.async { [self] in
      guard generation.load(ordering: .acquiring) == token, state == nil else { return }
      guard let deviceID = hal.defaultOutputDevice() else {
        return Log.debug("DUCK", "No default output device - skipping duck.")
      }
      guard let elements = hal.volumeElements(deviceID) else {
        return Log.debug("DUCK", "Output device exposes no settable volume - skipping duck.")
      }
      // Preserve per-channel levels so DACs without master volume keep stereo balance.
      var levels: [ElementLevel] = []
      var unconfirmed: [Int] = []
      for element in elements {
        guard let current = hal.readVolume(deviceID, element) else { continue }
        let target = min(max(current * fraction, 0), 1)
        var applied = current
        if target < current, hal.writeVolume(deviceID, element, target) {
          // Some drivers apply a write late and still report the old level here. Record stale
          // read-backs so we can re-read once after `confirmationDelay` before trusting `target`.
          let readBack = hal.readVolume(deviceID, element)
          if let readBack, readBack < current {
            applied = readBack
          } else {
            applied = target
            unconfirmed.append(levels.count)
          }
        }
        levels.append(ElementLevel(element: element, original: current, applied: applied))
      }
      if !unconfirmed.isEmpty {
        if confirmationDelay > 0 { Thread.sleep(forTimeInterval: confirmationDelay) }
        for index in unconfirmed {
          let existing = levels[index]
          if let readBack = hal.readVolume(deviceID, existing.element), readBack < existing.original
          {
            levels[index] = ElementLevel(
              element: existing.element, original: existing.original, applied: readBack)
          }
        }
      }
      guard levels.contains(where: { $0.applied < $0.original }) else {
        Log.debug("DUCK", "Output volume unchanged - skipping duck.")
        return
      }
      state = DuckedState(deviceID: deviceID, levels: levels)
      // If restore() arrived after writes began, it is already queued right behind us on this
      // serial queue. Leaving `state` populated lets it restore the confirmed hardware levels
      // without exposing a transient `isDucked == true`.
      guard generation.load(ordering: .acquiring) == token else { return }
      ducked.store(true, ordering: .releasing)
      let detail = levels.map { String(format: "%.2f -> %.2f", $0.original, $0.applied) }.joined(
        separator: ", ")
      Log.debug("DUCK", "Output ducked \(detail)")
    }
  }
  func restore() { restore(completion: nil) }
  @discardableResult func restoreAndWait(timeout: TimeInterval = 0.5) -> Bool {
    let done = DispatchSemaphore(value: 0)
    restore(completion: done)
    return done.wait(timeout: .now() + max(0, timeout)) == .success
  }
  private func restore(completion: DispatchSemaphore?) {
    generation.add(1, ordering: .releasing)
    queue.async { [self] in
      defer { completion?.signal() }
      guard let saved = state else { return }
      state = nil
      ducked.store(false, ordering: .releasing)
      // Check the entire device before restoring any channel.
      for level in saved.levels {
        guard let current = hal.readVolume(saved.deviceID, level.element) else { return }
        if abs(current - level.applied) > Self.userChangeTolerance {
          Log.debug("DUCK", "Volume changed by user mid-turn - leaving as-is.")
          return
        }
      }
      var restoredAny = false
      for level in saved.levels where level.applied != level.original {
        if hal.writeVolume(saved.deviceID, level.element, level.original) { restoredAny = true }
      }
      if restoredAny {
        let detail = saved.levels.map { String(format: "%.2f", $0.original) }.joined(
          separator: ", ")
        Log.debug("DUCK", "Output restored -> \(detail)")
      }
    }
  }
}
