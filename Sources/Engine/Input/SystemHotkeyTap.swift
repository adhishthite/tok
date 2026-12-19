// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import Foundation

/// A session event tap on the run loop of the thread that creates it. Starts disabled.
/// Invalidate it on that thread before releasing it: the tap holds an unretained pointer here.
final class SystemHotkeyTap: HotkeyTap {
  private let handler: (CGEventType, CGEvent) -> Void
  private var port: CFMachPort?
  private var source: CFRunLoopSource?

  /// Nil when macOS refuses the tap, which means a permission is missing.
  init?(mask: CGEventMask, handler: @escaping (CGEventType, CGEvent) -> Void) {
    self.handler = handler
    guard
      let port = CGEvent.tapCreate(
        tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
        eventsOfInterest: mask,
        callback: { _, type, event, context in
          if let context {
            Unmanaged<SystemHotkeyTap>.fromOpaque(context).takeUnretainedValue()
              .handler(type, event)
          }
          return Unmanaged.passUnretained(event)
        },
        userInfo: Unmanaged.passUnretained(self).toOpaque())
    else { return nil }
    self.port = port
    CGEvent.tapEnable(tap: port, enable: false)
    source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
    CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
  }

  func setEnabled(_ enabled: Bool) {
    guard let port else { return }
    CGEvent.tapEnable(tap: port, enable: enabled)
  }

  func invalidate() {
    if let port {
      CGEvent.tapEnable(tap: port, enable: false)
      // A disabled tap still holds its Mach port and run loop source. Without this a
      // settings change leaks one tap per engine restart (audit F33).
      CFMachPortInvalidate(port)
    }
    if let source { CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, .commonModes) }
    port = nil
    source = nil
  }
}
