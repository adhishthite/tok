// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AppKit
import ApplicationServices

enum FocusScreenResolver {
  private static let queue = DispatchQueue(label: "com.adhishthite.tok.focus", qos: .userInitiated)

  @MainActor static func displayID(of screen: NSScreen) -> CGDirectDisplayID? {
    screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
  }

  @MainActor static func resolve(
    frontmostPID pid: pid_t?,
    completion: @escaping @MainActor @Sendable (NSScreen?) -> Void
  ) {
    let top = NSScreen.screens.first?.frame.maxY ?? 0
    queue.async {
      let frame = pid.flatMap { focusedWindow($0, top: top) } ?? .null
      DispatchQueue.main.async {
        let screens = NSScreen.screens
        func area(_ screen: NSScreen) -> CGFloat {
          let overlap = frame.intersection(screen.frame)
          return overlap.width * overlap.height
        }
        let best = screens.max { area($0) < area($1) }
        let mouse = NSEvent.mouseLocation
        let fallback = screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        completion(best.flatMap { area($0) > 0 ? $0 : nil } ?? fallback)
      }
    }
  }

  private static func focusedWindow(_ pid: pid_t, top: CGFloat) -> CGRect? {
    // Share one 50 ms budget across all AX calls to an unresponsive process.
    let deadline = ProcessInfo.processInfo.systemUptime + 0.05
    func read(_ element: AXUIElement, _ key: String, _ type: CFTypeID) -> CFTypeRef? {
      let remaining = deadline - ProcessInfo.processInfo.systemUptime
      guard remaining > 0.002 else { return nil }
      AXUIElementSetMessagingTimeout(element, Float(remaining))
      var result: CFTypeRef?
      guard AXUIElementCopyAttributeValue(element, key as CFString, &result) == .success,
        let result, CFGetTypeID(result) == type
      else { return nil }
      return result
    }
    let app = AXUIElementCreateApplication(pid)
    guard let ref = read(app, kAXFocusedWindowAttribute, AXUIElementGetTypeID()) else { return nil }
    let window = ref as! AXUIElement
    var p = CGPoint.zero
    var size = CGSize.zero
    guard let position = read(window, kAXPositionAttribute, AXValueGetTypeID()),
      let dimensions = read(window, kAXSizeAttribute, AXValueGetTypeID()),
      AXValueGetValue(position as! AXValue, .cgPoint, &p),
      AXValueGetValue(dimensions as! AXValue, .cgSize, &size),
      size.width > 0, size.height > 0
    else { return nil }
    return CGRect(x: p.x, y: top - p.y - size.height, width: size.width, height: size.height)
  }
}
