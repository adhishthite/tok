// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import ApplicationServices
import Foundation

final class AXTextInjector {
  enum FallbackReason: Error, Equatable {
    case excludedApp, emptyText, missingTargetPID, targetMismatch, deadlineExceeded
    case noFocusedElement, unsupportedRole, roleNotEditable, attributeNotSettable
    case rejected(AXError)
    var label: String {
      switch self {
      case .excludedApp: return "excluded_app"
      case .emptyText: return "empty_text"
      case .missingTargetPID: return "missing_target_pid"
      case .targetMismatch: return "target_mismatch"
      case .deadlineExceeded: return "deadline_exceeded"
      case .noFocusedElement: return "no_focused_element"
      case .unsupportedRole: return "unsupported_role"
      case .roleNotEditable: return "role_not_editable"
      case .attributeNotSettable: return "attribute_not_settable"
      case .rejected(let error): return "ax_error_\(error.rawValue)"
      }
    }
  }
  enum IndeterminateReason: String, Equatable {
    case cannotComplete = "cannot_complete"
    case deadlineExceeded = "deadline_exceeded"
    case unexpectedError = "unexpected_error"
  }
  // An uncertain write may have succeeded. Only a fallback can safely paste.
  enum Outcome: Equatable {
    case inserted
    case fallback(FallbackReason)
    case indeterminate(IndeterminateReason)
  }
  struct PreparedTarget {
    let targetPID: pid_t
    let bundleID: String?
    let element: AXUIElement
    let isTextField: Bool
  }
  enum ProbeResult<Value> {
    case value(Value)
    case error(AXError)
    func get(_ reason: FallbackReason) throws(FallbackReason) -> Value {
      switch self {
      case .value(let value): return value
      case .error(let error):
        throw deterministicRejectionErrors.contains(error) ? .rejected(error) : reason
      }
    }
  }
  protocol Provider {
    func frontmostPID() -> pid_t?
    func appElement(for pid: pid_t) -> AXUIElement
    func setMessagingTimeout(_ element: AXUIElement, timeoutSeconds: Float) -> AXError
    func pid(of element: AXUIElement) -> ProbeResult<pid_t>
    func focusedElement(forApp app: AXUIElement) -> ProbeResult<AXUIElement>
    func role(of element: AXUIElement) -> ProbeResult<String>
    func subrole(of element: AXUIElement) -> ProbeResult<String>
    func isSelectedTextSettable(_ element: AXUIElement) -> ProbeResult<Bool>
    func setSelectedText(_ text: String, on element: AXUIElement) -> AXError
  }
  static let defaultTimeoutSeconds: TimeInterval = 0.05
  static let excludedBundleIDs: Set<String> = [
    "com.apple.terminal", "com.googlecode.iterm2", "dev.warp.warp-stable", "net.kovidgoyal.kitty",
    "com.github.wez.wezterm", "org.alacritty", "com.mitchellh.ghostty", "com.apple.safari",
    "com.google.chrome", "com.brave.browser", "company.thebrowser.browser", "org.mozilla.firefox",
    "com.microsoft.edgemac", "com.tinyspeck.slackmacgap", "com.hnc.discord", "notion.id",
    "md.obsidian", "com.apple.dt.xcode", "com.microsoft.vscode", "com.microsoft.vscodeinsiders",
    "com.todesktop.230313mzl4w4u92", "dev.zed.zed",
  ]
  static let excludedBundleIDPrefixes = [
    "com.jetbrains.", "com.google.chrome.", "org.chromium.", "com.electron.",
  ]
  static let editableRoles: Set<String> = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole]
  static let deterministicRejectionErrors: Set<AXError> = [
    .attributeUnsupported, .illegalArgument, .invalidUIElement, .noValue, .notImplemented,
    .actionUnsupported, .apiDisabled,
  ]
  private let provider: Provider
  private let timeout: TimeInterval
  private let now: () -> TimeInterval
  init(
    provider: Provider = SystemAXProvider(), timeoutSeconds: TimeInterval = defaultTimeoutSeconds,
    now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
  ) {
    self.provider = provider
    timeout = max(0, timeoutSeconds)
    self.now = now
  }
  static func isExcluded(bundleID: String?) -> Bool {
    guard let id = bundleID?.lowercased() else { return false }
    return excludedBundleIDs.contains(id) || excludedBundleIDPrefixes.contains(where: id.hasPrefix)
  }
  private func withRemainingBudget<T>(
    _ end: TimeInterval, _ element: AXUIElement, _ reason: FallbackReason, _ call: () -> T
  ) throws(FallbackReason) -> T {
    let budget = Float(end - now())
    guard budget > 0 else { throw .deadlineExceeded }
    let status = provider.setMessagingTimeout(element, timeoutSeconds: budget)
    if status != .success {
      throw Self.deterministicRejectionErrors.contains(status) ? .rejected(status) : reason
    }
    guard now() < end else { throw .deadlineExceeded }
    return call()
  }
  private func verify(_ pid: pid_t, _ end: TimeInterval) throws(FallbackReason) {
    let budget = Float(end - now())
    guard budget > 0 else { throw .deadlineExceeded }
    let current = FrontmostAppCache.$focusBudget.withValue(budget) { provider.frontmostPID() }
    guard now() < end else { throw .deadlineExceeded }
    guard current == pid else { throw .targetMismatch }
  }
  private func focused(_ pid: pid_t, _ end: TimeInterval) throws(FallbackReason) -> AXUIElement {
    let app = provider.appElement(for: pid)
    return try withRemainingBudget(end, app, .noFocusedElement) {
      provider.focusedElement(forApp: app)
    }.get(.noFocusedElement)
  }
  private func checkSubrole(_ element: AXUIElement, _ end: TimeInterval) throws(FallbackReason) {
    let result = try withRemainingBudget(end, element, .roleNotEditable) {
      provider.subrole(of: element)
    }
    switch result {
    case .value(let subrole):
      guard subrole != kAXSecureTextFieldSubrole as String else { throw .roleNotEditable }
    case .error(.attributeUnsupported), .error(.noValue): break
    case .error: throw .roleNotEditable
    }
  }
  private func probe(_ pid: pid_t, _ bundleID: String?, _ end: TimeInterval)
    throws(FallbackReason) -> PreparedTarget
  {
    try verify(pid, end)
    let element = try focused(pid, end)
    guard now() < end else { throw .deadlineExceeded }
    guard try provider.pid(of: element).get(.targetMismatch) == pid else { throw .targetMismatch }
    let role = try withRemainingBudget(end, element, .unsupportedRole) {
      provider.role(of: element)
    }.get(.unsupportedRole)
    guard Self.editableRoles.contains(role) else { throw .unsupportedRole }
    let isTextField = role == kAXTextFieldRole as String
    if isTextField { try checkSubrole(element, end) }
    let writable = try withRemainingBudget(end, element, .attributeNotSettable) {
      provider.isSelectedTextSettable(element)
    }.get(.attributeNotSettable)
    guard now() < end else { throw .deadlineExceeded }
    guard writable else { throw .attributeNotSettable }
    return PreparedTarget(
      targetPID: pid, bundleID: bundleID, element: element, isTextField: isTextField)
  }
  func prepareTarget(targetPID: pid_t?, bundleID: String?) -> PreparedTarget? {
    guard !Self.isExcluded(bundleID: bundleID), let pid = targetPID, pid > 0 else { return nil }
    return try? probe(pid, bundleID, now() + timeout)
  }
  func inject(text: String, targetPID: pid_t?, bundleID: String?) -> Outcome {
    inject(text: text, targetPID: targetPID, bundleID: bundleID, prepared: nil)
  }
  func inject(text: String, targetPID: pid_t?, bundleID: String?, prepared: PreparedTarget?)
    -> Outcome
  {
    if Self.isExcluded(bundleID: bundleID) { return .fallback(.excludedApp) }
    guard !text.isEmpty else { return .fallback(.emptyText) }
    guard let pid = targetPID, pid > 0 else { return .fallback(.missingTargetPID) }
    let end = now() + timeout
    do {
      let element: AXUIElement
      if let prepared, prepared.targetPID == pid, prepared.bundleID == bundleID {
        // A field switch inside the same process must never write to the old field.
        element = try focused(pid, end)
        guard CFEqual(element, prepared.element) else { return .fallback(.targetMismatch) }
        // A text field can switch to secure entry without changing its identity.
        if prepared.isTextField { try checkSubrole(element, end) }
      } else {
        element = try probe(pid, bundleID, end).element
      }
      try verify(pid, end)
      let status = try withRemainingBudget(end, element, .attributeNotSettable) {
        provider.setSelectedText(text, on: element)
      }
      if status == .success { return .inserted }
      if Self.deterministicRejectionErrors.contains(status) { return .fallback(.rejected(status)) }
      if status == .cannotComplete { return .indeterminate(.cannotComplete) }
      return .indeterminate(now() >= end ? .deadlineExceeded : .unexpectedError)
    } catch { return .fallback(error) }
  }
}

struct SystemAXProvider: AXTextInjector.Provider {
  static let minimumTimeoutSeconds: Float = 0.001
  var currentPID: () -> pid_t? = FrontmostAppCache.focusedApplicationPID
  var applyTimeout: (AXUIElement, Float) -> AXError = AXUIElementSetMessagingTimeout
  func frontmostPID() -> pid_t? { currentPID() }
  func appElement(for pid: pid_t) -> AXUIElement {
    bounded(AXUIElementCreateApplication(pid))
  }
  func setMessagingTimeout(_ element: AXUIElement, timeoutSeconds: Float) -> AXError {
    applyTimeout(element, timeoutSeconds > 0 ? timeoutSeconds : Self.minimumTimeoutSeconds)
  }
  private func bounded(_ element: AXUIElement) -> AXUIElement {
    _ = applyTimeout(element, Float(AXTextInjector.defaultTimeoutSeconds))
    return element
  }
  func pid(of element: AXUIElement) -> AXTextInjector.ProbeResult<pid_t> {
    var pid: pid_t = 0
    let error = AXUIElementGetPid(element, &pid)
    return error == .success ? .value(pid) : .error(error)
  }
  func focusedElement(forApp app: AXUIElement) -> AXTextInjector.ProbeResult<AXUIElement> {
    var ref: CFTypeRef?
    let error = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &ref)
    guard error == .success else { return .error(error) }
    guard let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return .error(.noValue) }
    return .value(bounded(ref as! AXUIElement))
  }
  func role(of element: AXUIElement) -> AXTextInjector.ProbeResult<String> {
    stringAttribute(kAXRoleAttribute, of: element)
  }
  func subrole(of element: AXUIElement) -> AXTextInjector.ProbeResult<String> {
    stringAttribute(kAXSubroleAttribute, of: element)
  }
  private func stringAttribute(_ name: String, of element: AXUIElement)
    -> AXTextInjector.ProbeResult<String>
  {
    var ref: CFTypeRef?
    let error = AXUIElementCopyAttributeValue(element, name as CFString, &ref)
    guard error == .success else { return .error(error) }
    guard let value = ref as? String else { return .error(.failure) }
    return .value(value)
  }
  func isSelectedTextSettable(_ element: AXUIElement) -> AXTextInjector.ProbeResult<Bool> {
    var settable = DarwinBoolean(false)
    let error = AXUIElementIsAttributeSettable(
      element, kAXSelectedTextAttribute as CFString, &settable)
    return error == .success ? .value(settable.boolValue) : .error(error)
  }
  func setSelectedText(_ text: String, on element: AXUIElement) -> AXError {
    AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFTypeRef)
  }
}
