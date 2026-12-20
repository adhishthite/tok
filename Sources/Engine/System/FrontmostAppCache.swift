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
      focusedProcess: Self.focusedApplicationPID, focusedElementProcess: Self.focusedElementPID,
      workspaceProcess: { NSWorkspace.shared.frontmostApplication?.processIdentifier })
  }

  init(
    center: NotificationCenter = NSWorkspace.shared.notificationCenter,
    initial: FrontmostApp? = NSWorkspace.shared.frontmostApplication.map(FrontmostApp.init),
    focusedProcess: @escaping () -> pid_t?,
    focusedElementProcess: (() -> pid_t?)? = nil,
    workspaceProcess: @escaping () -> pid_t?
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

  static let queryTimeout: Float = 0.05
  // A shorter caller budget limits the validity of the answer, never the process default.
  @TaskLocal static var focusBudget = queryTimeout

  /// A matching activation can be used for speculative work. Verify live before delivery.
  func cachedOrVerifiedPID(expected: pid_t?, timeout: Float = queryTimeout) -> pid_t? {
    if let expected, current?.processIdentifier == expected { return expected }
    return verifiedProcessIdentifier(timeout: timeout)
  }

  func verifiedProcessIdentifier() -> pid_t? {
    verifiedProcessIdentifier(timeout: Self.focusBudget)
  }

  func verifiedProcessIdentifier(timeout: Float) -> pid_t? {
    let budget = min(timeout, Self.focusBudget)
    guard budget > 0 else { return nil }
    let deadline = DispatchTime.now() + Double(budget)
    // Accessory panels can hold keyboard focus without becoming the active workspace app.
    guard let pid = focusedProcess(), pid > 0, workspaceProcess() == pid, .now() < deadline else {
      return nil
    }
    return pid
  }

  func ownsFocusedElement(_ pid: pid_t) -> Bool {
    focusedElementProcess() == pid
  }

  func verifiedDirectInsertionPID() -> pid_t? {
    let deadline = DispatchTime.now() + Double(Self.focusBudget)
    guard let pid = verifiedProcessIdentifier(), ownsFocusedElement(pid), .now() < deadline
    else { return nil }
    return pid
  }

  // This timeout is process-wide. Use the same fixed default as PermissionHealthProbe.
  // The injector checks its own deadline again after the query, before any write.
  private static let timeoutStatus = AXUIElementSetMessagingTimeout(
    AXUIElementCreateSystemWide(), queryTimeout)

  static func focusedApplicationPID() -> pid_t? {
    focusedPID(kAXFocusedApplicationAttribute as CFString)
  }

  static func focusedElementPID() -> pid_t? {
    focusedPID(kAXFocusedUIElementAttribute as CFString)
  }

  private static func focusedPID(_ attribute: CFString) -> pid_t? {
    guard focusBudget > 0, timeoutStatus == .success else { return nil }
    let systemWide = AXUIElementCreateSystemWide()
    var value: CFTypeRef?
    guard
      AXUIElementCopyAttributeValue(systemWide, attribute, &value) == .success,
      let value, CFGetTypeID(value) == AXUIElementGetTypeID()
    else { return nil }
    var pid: pid_t = 0
    guard AXUIElementGetPid(value as! AXUIElement, &pid) == .success, pid > 0 else { return nil }
    return pid
  }
}
