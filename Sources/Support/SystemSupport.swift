// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AppKit
import CoreAudio

/// Holds Core Audio registrations for the lifetime of the visible device picker.
final class AudioDeviceChanges {
  private let listener: AudioObjectPropertyListenerBlock

  init(onChange: @escaping @Sendable () -> Void) {
    listener = { _, _ in onChange() }
    update(AudioObjectAddPropertyListenerBlock)
  }
  deinit { update(AudioObjectRemovePropertyListenerBlock) }

  private func update(
    _ change: (
      AudioObjectID, UnsafePointer<AudioObjectPropertyAddress>, DispatchQueue?,
      @escaping AudioObjectPropertyListenerBlock
    ) -> OSStatus
  ) {
    for selector in [
      kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice,
    ] {
      var address = AudioObjectPropertyAddress(
        mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
      _ = change(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener)
    }
  }
}

enum BuildIdentity {
  private static func info(_ key: String) -> String? {
    Bundle.main.object(forInfoDictionaryKey: key) as? String
  }
  static var updateFeed: URL? { info("SUFeedURL").flatMap(URL.init(string:)) }
  static var revision: String { info("TokSourceRevision") ?? "unversioned" }
  static var copyright: String {
    info("NSHumanReadableCopyright") ?? "Copyright 2026 Adhish Thite."
  }
  static var version: String {
    guard let short = info("CFBundleShortVersionString") else { return "Development" }
    guard let build = info("CFBundleVersion"), build != short else { return short }
    return "\(short) (\(build))"
  }
  static var report: String {
    "Tok \(version), revision \(revision), \(ProcessInfo.processInfo.operatingSystemVersionString)"
  }
}

enum RuntimeReport {
  private static let queue = DispatchQueue(
    label: "com.adhishthite.tok.runtime-report", qos: .utility)

  @MainActor static func write(
    status: String, permissions: PermissionStatus, hasAPIKey: Bool, latency: String
  ) {
    #if DEBUG
      let arguments = ProcessInfo.processInfo.arguments
      guard let flag = arguments.firstIndex(of: "--status-file"),
        arguments.indices.contains(flag + 1)
      else { return }
      let url = URL(fileURLWithPath: arguments[flag + 1])
      let values: [String: Any] = [
        "windows": NSApplication.shared.windows.filter(\.isVisible).map(\.title),
        "pid": ProcessInfo.processInfo.processIdentifier, "status": status, "latency": latency,
        "microphone": permissions.microphone, "accessibility": permissions.accessibility,
        "inputMonitoring": permissions.inputMonitoring, "hasAPIKey": hasAPIKey,
        "build": BuildIdentity.revision,
      ]
      guard let data = try? JSONSerialization.data(withJSONObject: values, options: [.sortedKeys])
      else { return }
      queue.async { try? data.write(to: url, options: .atomic) }
    #endif
  }
}
