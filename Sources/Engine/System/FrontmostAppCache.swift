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
  private let focusedProcess: (DispatchTime) -> Focus
  private let focusedElementProcess: () -> pid_t?
  private let workspaceProcess: () -> pid_t?

  init(
    center: NotificationCenter = NSWorkspace.shared.notificationCenter,
    initial: FrontmostApp? = NSWorkspace.shared.frontmostApplication.map(FrontmostApp.init),
    focusedProcess: (() -> pid_t?)? = nil,
    focusedElementProcess: (() -> pid_t?)? = nil,
    workspaceProcess: @escaping () -> pid_t? = {
      NSWorkspace.shared.frontmostApplication?.processIdentifier
    },
    query: AXFocusQuery = AXFocusQuery()
  ) {
    self.center = center
    self.latest = initial
    self.focusedProcess = { deadline in
      if let focusedProcess { return Focus(status: .success, pid: focusedProcess()) }
      return Self.applicationFocus(query, deadline: deadline)
    }
    self.focusedElementProcess = focusedElementProcess ?? focusedProcess ?? query.focusedElementPID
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

  func verifiedProcessIdentifier(timeout: Float = queryTimeout, expected: pid_t? = nil) -> pid_t? {
    let budget = min(timeout, Self.focusBudget)
    guard budget > 0 else { return nil }
    let deadline = DispatchTime.now() + Double(budget)
    let focus = focusedProcess(deadline)
    let workspace = workspaceProcess()
    let late = DispatchTime.now() >= deadline
    // Accessory panels can hold keyboard focus without becoming the active workspace app.
    guard let pid = focus.pid, pid > 0, workspace == pid, expected == nil || expected == pid,
      focus.rejection == nil, !late
    else {
      if let expected {
        let reason = late ? "deadline" : focus.rejection ?? "PID mismatch"
        Log.debug(
          "INJECT",
          "Paste declined (\(reason)) target=\(expected) workspace=\(workspace.map(String.init) ?? "nil")"
            + " axStatus=\(focus.status.rawValue) axPID=\(focus.pid.map(String.init) ?? "nil")")
      }
      return nil
    }
    return pid
  }

  func ownsFocusedElement(_ pid: pid_t) -> Bool {
    focusedElementProcess() == pid
  }

  func verifiedDirectInsertionPID() -> pid_t? {
    let deadline = DispatchTime.now() + Double(Self.focusBudget)
    guard let pid = verifiedProcessIdentifier(), .now() < deadline, ownsFocusedElement(pid),
      .now() < deadline
    else { return nil }
    return pid
  }

  static func focusedApplicationPID() -> pid_t? {
    AXFocusQuery().strictPID(kAXFocusedApplicationAttribute)
  }

  private struct Focus {
    let status: AXError
    let pid: pid_t?
    var rejection: String?
  }

  private static func applicationFocus(_ query: AXFocusQuery, deadline: DispatchTime) -> Focus {
    let (status, value) = query.system(kAXFocusedApplicationAttribute)
    guard status == .success || status == .noValue, let pid = AXFocusQuery.pid(value) else {
      return Focus(status: status, pid: nil, rejection: "AX application unavailable")
    }
    var focus = Focus(status: status, pid: pid)
    guard status == .noValue else { return focus }

    // Chromium can return the focused application before it exposes a focused field.
    // Never substitute the workspace app here. It may be behind a non-activating panel.
    let (check, frontmost) = query.frontmost(value, deadline: deadline)
    guard check == .success, frontmost, DispatchTime.now() < deadline else {
      focus.rejection =
        check == .success ? "AXFrontmost=false" : "AXFrontmost status=\(check.rawValue)"
      return focus
    }
    // A panel may have acquired keyboard focus during the extra round trip.
    // Any conflicting owner vetoes paste. Only .success can establish direct insertion.
    let (elementStatus, element) = query.system(kAXFocusedUIElementAttribute)
    if elementStatus == .noValue && element == nil { return focus }
    let owner = AXFocusQuery.pid(element)
    if (elementStatus != .success && elementStatus != .noValue) || owner != pid {
      focus.rejection =
        "AX element status=\(elementStatus.rawValue) pid=\(owner.map(String.init) ?? "nil")"
    }
    return focus
  }
}

/// Shared read-only AX queries. The permission probe can check reachability even when
/// the focus information is insufficient to authorize a paste.
struct AXFocusQuery {
  typealias Reply = (AXError, CFTypeRef?)

  // A system-wide timeout changes the process default. Never shorten it for one caller.
  private static let timeoutStatus = AXUIElementSetMessagingTimeout(
    AXUIElementCreateSystemWide(), FrontmostAppCache.queryTimeout)

  var system: (String) -> Reply = { attribute in
    guard timeoutStatus == .success else { return (timeoutStatus, nil) }
    return read(AXUIElementCreateSystemWide(), attribute)
  }
  var setTimeout: (AXUIElement, Float) -> AXError = AXUIElementSetMessagingTimeout
  var readFrontmost: (AXUIElement) -> Reply = { read($0, kAXFrontmostAttribute) }

  private static func read(_ element: AXUIElement, _ attribute: String) -> Reply {
    // The SDK marks the out parameter CF_RETURNS_RETAINED, including a populated .noValue.
    var value: CFTypeRef? = nil
    let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
    return (status, value)
  }

  static func pid(_ value: CFTypeRef?) -> pid_t? {
    guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
    var pid: pid_t = 0
    guard AXUIElementGetPid(value as! AXUIElement, &pid) == .success, pid > 0 else { return nil }
    return pid
  }

  func focusedElementPID() -> pid_t? {
    strictPID(kAXFocusedUIElementAttribute)
  }

  func strictPID(_ attribute: String) -> pid_t? {
    guard FrontmostAppCache.focusBudget > 0 else { return nil }
    let (status, value) = system(attribute)
    return status == .success ? Self.pid(value) : nil
  }

  func frontmost(_ value: CFTypeRef?, deadline: DispatchTime) -> (AXError, Bool) {
    guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else {
      return (.invalidUIElement, false)
    }
    let application = value as! AXUIElement
    let now = DispatchTime.now()
    guard now < deadline else { return (.cannotComplete, false) }
    let remaining = Float(deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000_000
    let timeout = setTimeout(application, remaining)
    guard timeout == .success else { return (timeout, false) }
    guard DispatchTime.now() < deadline else { return (.cannotComplete, false) }
    let (status, flag) = readFrontmost(application)
    guard DispatchTime.now() < deadline else { return (.cannotComplete, false) }
    guard status == .success else { return (status, false) }
    guard let flag, CFGetTypeID(flag) == CFBooleanGetTypeID() else { return (.noValue, false) }
    return (.success, CFEqual(flag, kCFBooleanTrue))
  }
}
