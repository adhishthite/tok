// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AppKit
import ApplicationServices

/// Answers "which app is in front" from any queue, so the turn pipeline never waits on main.
///
/// `current` is the last activation NSWorkspace announced. It is cheap, and it can trail a
/// Cmd+Tab by one main run loop pass, so it may prepare a paste but never authorize one.
/// `verifiedProcessIdentifier()` asks the Accessibility server for the answer as of now.
final class FrontmostAppCache: @unchecked Sendable {
  private let lock = NSLock()
  private var latest: FrontmostApp?
  private let center: NotificationCenter
  private var observer: NSObjectProtocol?
  private let focusedProcess: () -> pid_t?
  private let focusedElementProcess: () -> pid_t?
  private let workspaceProcess: () -> pid_t?

  convenience init() {
    self.init(
      center: NSWorkspace.shared.notificationCenter,
      initial: NSWorkspace.shared.frontmostApplication.map(FrontmostApp.init),
      focusedProcess: Self.focusedApplicationPID,
      focusedElementProcess: Self.focusedElementPID,
      workspaceProcess: { NSWorkspace.shared.frontmostApplication?.processIdentifier })
  }

  init(
    center: NotificationCenter = NSWorkspace.shared.notificationCenter,
    initial: FrontmostApp? = NSWorkspace.shared.frontmostApplication.map(FrontmostApp.init),
    focusedProcess: @escaping () -> pid_t? = FrontmostAppCache.focusedApplicationPID,
    focusedElementProcess: (() -> pid_t?)? = nil,
    workspaceProcess: @escaping () -> pid_t? = {
      NSWorkspace.shared.frontmostApplication?.processIdentifier
    }
  ) {
    self.center = center
    self.latest = initial
    self.focusedProcess = focusedProcess
    self.focusedElementProcess = focusedElementProcess ?? focusedProcess
    self.workspaceProcess = workspaceProcess
    // No queue: the update happens on the posting thread, with no extra hop to fall behind.
    observer = center.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: nil
    ) { [weak self] notification in
      guard
        let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
          as? NSRunningApplication
      else { return }
      self?.update(FrontmostApp(application))
    }
  }

  deinit {
    if let observer { center.removeObserver(observer) }
  }

  /// Any thread.
  var current: FrontmostApp? {
    lock.lock()
    defer { lock.unlock() }
    return latest
  }

  func update(_ app: FrontmostApp?) {
    lock.lock()
    latest = app
    lock.unlock()
  }

  /// Verifies which application owns keyboard focus right now for clipboard paste.
  /// Requires agreement between the live Accessibility focused application and the live
  /// NSWorkspace frontmost app. A missing or conflicting answer (including a non-activating
  /// panel holding focus over the workspace app) fails closed and never authorizes delivery.
  func verifiedProcessIdentifier() -> pid_t? {
    guard let pid = focusedProcess(), pid > 0, workspaceProcess() == pid else { return nil }
    return pid
  }

  /// Verifies system-wide focused element ownership for direct Accessibility insertion.
  /// Requires both application-level focus verification and that the system-wide focused UI
  /// element belongs to the same process (so helper-hosted fields fall back to clipboard paste
  /// and overlays cannot hijack direct writes).
  func verifiedDirectInsertionPID() -> pid_t? {
    guard let pid = verifiedProcessIdentifier(),
      let elementPID = focusedElementProcess(), elementPID == pid
    else { return nil }
    return pid
  }

  /// How long an unresponsive app may hold up the query. The default is several seconds.
  /// PermissionHealthProbe sets the same value, so neither undoes the other's limit.
  static let queryTimeout: Float = 0.25

  private static let systemWide: AXUIElement = {
    let element = AXUIElementCreateSystemWide()
    // On this element the timeout is the process default. Other Accessibility callers in Tok
    // set their own, shorter one on the element they query.
    AXUIElementSetMessagingTimeout(element, queryTimeout)
    return element
  }()

  static func focusedApplicationPID() -> pid_t? {
    var value: CFTypeRef?
    guard
      AXUIElementCopyAttributeValue(
        systemWide, kAXFocusedApplicationAttribute as CFString, &value) == .success,
      let value, CFGetTypeID(value) == AXUIElementGetTypeID()
    else { return nil }
    var pid: pid_t = 0
    guard AXUIElementGetPid(value as! AXUIElement, &pid) == .success, pid > 0 else { return nil }
    return pid
  }

  static func focusedElementPID() -> pid_t? {
    var value: CFTypeRef?
    guard
      AXUIElementCopyAttributeValue(
        systemWide, kAXFocusedUIElementAttribute as CFString, &value) == .success,
      let value, CFGetTypeID(value) == AXUIElementGetTypeID()
    else { return nil }
    var pid: pid_t = 0
    guard AXUIElementGetPid(value as! AXUIElement, &pid) == .success, pid > 0 else { return nil }
    return pid
  }
}
