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
  private let isRegularApp: (pid_t) -> Bool

  init(
    center: NotificationCenter = NSWorkspace.shared.notificationCenter,
    initial: FrontmostApp? = NSWorkspace.shared.frontmostApplication.map(FrontmostApp.init),
    focusedProcess: @escaping () -> pid_t? = FrontmostAppCache.focusedApplicationPID,
    isRegularApp: @escaping (pid_t) -> Bool = {
      NSRunningApplication(processIdentifier: $0)?.activationPolicy == .regular
    }
  ) {
    self.center = center
    self.latest = initial
    self.focusedProcess = focusedProcess
    self.isRegularApp = isRegularApp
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

  /// Any thread but main: the query is a round trip to another process. The process a paste
  /// would reach right now.
  ///
  /// A launcher or Spotlight panel holds keyboard focus without becoming the frontmost app, and
  /// the turn recorded the frontmost app, so an answer that is not a regular app defers to the
  /// cache. So does a query that fails, which some apps cause while they are busy.
  func verifiedProcessIdentifier() -> pid_t? {
    if let focused = focusedProcess(), isRegularApp(focused) { return focused }
    return current?.processIdentifier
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
}
