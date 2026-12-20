// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AVFoundation
import ApplicationServices
import CoreGraphics
import Foundation

enum PermissionChecker {
  static func verifyAll() -> (accessibility: Bool, microphone: Bool) {
    (AXIsProcessTrusted(), AVCaptureDevice.authorizationStatus(for: .audio) == .authorized)
  }
}

/// Checks whether granted permissions still work without requesting access or
/// attaching an event tap to a run loop.
public final class PermissionHealthProbe: Sendable {
  public enum Result: Equatable, Sendable {
    case healthy
    case denied
    case staleGrant(detail: String)
  }
  private static let queue = DispatchQueue(
    label: "com.adhishthite.tok.permission-health", qos: .utility)
  private let accessibilityGranted: @Sendable () -> Bool
  private let inputMonitoringGranted: @Sendable () -> Bool
  private let focusedApplicationProbe: @Sendable () -> AXError
  private let listenOnlyProbe: @Sendable () -> Bool
  public convenience init() {
    self.init(
      accessibilityGranted: { AXIsProcessTrusted() },
      inputMonitoringGranted: { CGPreflightListenEventAccess() },
      focusedApplicationProbe: { Self.probeFocusedApplication() },
      listenOnlyProbe: { Self.probeListenOnlyTap() })
  }
  init(
    accessibilityGranted: @escaping @Sendable () -> Bool,
    inputMonitoringGranted: @escaping @Sendable () -> Bool,
    focusedApplicationProbe: @escaping @Sendable () -> AXError,
    listenOnlyProbe: @escaping @Sendable () -> Bool
  ) {
    self.accessibilityGranted = accessibilityGranted
    self.inputMonitoringGranted = inputMonitoringGranted
    self.focusedApplicationProbe = focusedApplicationProbe
    self.listenOnlyProbe = listenOnlyProbe
  }
  public func check(requiresInputMonitoring: Bool = true) async -> Result {
    await withCheckedContinuation { continuation in
      Self.queue.async {
        continuation.resume(returning: self.probe(requiresInputMonitoring: requiresInputMonitoring))
      }
    }
  }
  private func probe(requiresInputMonitoring: Bool) -> Result {
    guard accessibilityGranted(), !requiresInputMonitoring || inputMonitoringGranted() else {
      return .denied
    }
    let status = focusedApplicationProbe()
    guard status == .success else {
      return .staleGrant(detail: "Accessibility focus probe failed (status \(status.rawValue)).")
    }
    if requiresInputMonitoring && !listenOnlyProbe() {
      return .staleGrant(detail: "Input Monitoring could not create a listen-only event tap.")
    }
    return .healthy
  }
  private static func probeFocusedApplication() -> AXError {
    let system = AXUIElementCreateSystemWide()
    // On this element the timeout is the process default, which FrontmostAppCache sets once.
    let timeout = AXUIElementSetMessagingTimeout(system, FrontmostAppCache.queryTimeout)
    guard timeout == .success else { return timeout }
    var application: CFTypeRef?
    let status = AXUIElementCopyAttributeValue(
      system, kAXFocusedApplicationAttribute as CFString, &application)
    return status == .success && application == nil ? .noValue : status
  }
  private static func probeListenOnlyTap() -> Bool {
    guard
      let tap = CGEvent.tapCreate(
        tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
        eventsOfInterest: CGEventMask(1) << CGEventType.keyDown.rawValue,
        callback: { _, _, event, _ in Unmanaged.passUnretained(event) }, userInfo: nil)
    else { return false }
    CFMachPortInvalidate(tap)
    return true
  }
}
