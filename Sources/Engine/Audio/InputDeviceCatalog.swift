// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import CoreAudio
import Foundation
import IOKit

// Shared property reads use the concrete value size, including retained CF strings.
private let system = AudioObjectID(kAudioObjectSystemObject)
func audioProperty<T: BitwiseCopyable>(
  _ id: AudioObjectID, _ address: AudioObjectPropertyAddress, _ initial: T
) -> T? {
  var key = address
  var value = initial
  var size = UInt32(MemoryLayout<T>.size)
  return AudioObjectGetPropertyData(id, &key, 0, nil, &size, &value) == noErr ? value : nil
}
private func global(_ selector: UInt32) -> AudioObjectPropertyAddress {
  .init(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
}
func defaultAudioDevice(_ selector: UInt32) -> AudioDeviceID? {
  audioProperty(system, global(selector), AudioDeviceID(0)).flatMap { $0 == 0 ? nil : $0 }
}

public struct InputDeviceCatalog {
  public struct Device: Sendable {
    public let id: AudioDeviceID
    public let name, uid, transport: String
    public let isDefault: Bool
    public init(id: AudioDeviceID, name: String, uid: String, transport: String, isDefault: Bool) {
      (self.id, self.name, self.uid, self.transport, self.isDefault) = (
        id, name, uid, transport, isDefault
      )
    }
    var label: String { "\(name) [\(transport)]" }
  }
  public static func inputDevices() -> [Device] {
    var address = global(kAudioHardwarePropertyDevices)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else {
      return []
    }
    var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else {
      return []
    }
    let defaultID = defaultInputDevice()
    return ids.filter { hasInputStreams($0) }.map { describe($0, isDefault: $0 == defaultID) }
  }
  static func defaultInputDevice() -> AudioDeviceID? {
    defaultAudioDevice(kAudioHardwarePropertyDefaultInputDevice)
  }
  static func describe(_ id: AudioDeviceID, isDefault: Bool) -> Device {
    Device(
      id: id, name: stringProperty(id, kAudioObjectPropertyName) ?? "Unknown Input (\(id))",
      uid: stringProperty(id, kAudioDevicePropertyDeviceUID) ?? "", transport: transportName(id),
      isDefault: isDefault)
  }
  /// Matches exact UID first (stable across renames), then case-insensitive name substring.
  public static func match(_ query: String, in devices: [Device]) -> Device? {
    let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !q.isEmpty else { return nil }
    if let exact = devices.first(where: { $0.uid == q }) { return exact }
    let lowered = q.lowercased()
    return devices.first(where: { $0.name.lowercased().contains(lowered) })
  }
  /// Clamshell state from `IOPMrootDomain`, or nil when unavailable.
  static func lidClosed() -> Bool? {
    let service = IOServiceGetMatchingService(
      kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    guard service != 0 else { return nil }
    defer { IOObjectRelease(service) }
    return IORegistryEntryCreateCFProperty(
      service, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
      as? Bool
  }
  /// `INPUT_DEVICE=auto`: built-in mic when lid open, physical external when lid closed.
  /// Virtual and aggregate devices are never auto-selected.
  static func autoSelection(in devices: [Device], lidClosed: Bool) -> Device? {
    let wanted = devices.filter {
      lidClosed
        ? !["builtin", "virtual", "aggregate"].contains($0.transport) : $0.transport == "builtin"
    }
    return wanted.first(where: { $0.isDefault }) ?? wanted.first
      ?? devices.first(where: { $0.isDefault })
  }
  private static func hasInputStreams(_ id: AudioDeviceID) -> Bool {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyStreams, mScope: kAudioDevicePropertyScopeInput, mElement: 0)
    var size: UInt32 = 0
    return AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr && size > 0
  }
  private static func stringProperty(_ id: AudioDeviceID, _ selector: UInt32) -> String? {
    let value = audioProperty(id, global(selector), nil as Unmanaged<CFString>?) ?? nil
    return value?.takeRetainedValue() as String?
  }
  private static func transportName(_ id: AudioDeviceID) -> String {
    switch audioProperty(id, global(kAudioDevicePropertyTransportType), UInt32(0)) ?? 0 {
    case kAudioDeviceTransportTypeBuiltIn: return "builtin"
    case kAudioDeviceTransportTypeUSB: return "usb"
    case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
      return "bluetooth"
    case kAudioDeviceTransportTypeDisplayPort: return "displayport"
    case kAudioDeviceTransportTypeThunderbolt: return "thunderbolt"
    case kAudioDeviceTransportTypeHDMI: return "hdmi"
    case kAudioDeviceTransportTypePCI: return "pci"
    case kAudioDeviceTransportTypeFireWire: return "firewire"
    case kAudioDeviceTransportTypeAirPlay: return "airplay"
    case kAudioDeviceTransportTypeAggregate: return "aggregate"
    case kAudioDeviceTransportTypeVirtual: return "virtual"
    case kAudioDeviceTransportTypeContinuityCaptureWired,
      kAudioDeviceTransportTypeContinuityCaptureWireless:
      return "continuity"
    default: return "unknown"
    }
  }
}
