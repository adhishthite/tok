// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import ApplicationServices
import Foundation

final class AXTextInjector {
  static let defaultTimeoutSeconds: TimeInterval = 0.050

  /// 22 exact bundle IDs covering terminals, browsers, Electron apps, and IDEs.
  static let excludedBundleIDs: Set<String> = [
    // Terminals (7)
    "com.apple.terminal",
    "com.googlecode.iterm2",
    "dev.warp.warp-stable",
    "net.kovidgoyal.kitty",
    "com.github.wez.wezterm",
    "org.alacritty",
    "com.mitchellh.ghostty",
    // Browsers (6)
    "com.apple.safari",
    "com.google.chrome",
    "com.brave.browser",
    "company.thebrowser.browser",
    "org.mozilla.firefox",
    "com.microsoft.edgemac",
    // Electron apps (4)
    "com.tinyspeck.slackmacgap",
    "com.hnc.discord",
    "notion.id",
    "md.obsidian",
    // IDEs and code editors (5)
    "com.apple.dt.xcode",
    "com.microsoft.vscode",
    "com.microsoft.vscodeinsiders",
    "com.todesktop.230313mzl4w4u92",
    "dev.zed.zed",
  ]

  /// 4 bundle ID prefixes covering JetBrains IDEs, Chrome channels, Chromium forks, and Electron.
  static let excludedBundleIDPrefixes: [String] = [
    "com.jetbrains.",
    "com.google.chrome.",
    "org.chromium.",
    "com.electron.",
  ]

  static let editableRoles: Set<String> = [
    kAXTextFieldRole as String,
    kAXTextAreaRole as String,
    kAXComboBoxRole as String,
  ]

  static let deterministicRejectionErrors: Set<AXError> = [
    .attributeUnsupported,
    .illegalArgument,
    .invalidUIElement,
    .noValue,
    .notImplemented,
    .actionUnsupported,
    .apiDisabled,
  ]

  private let provider: Provider
  private let timeoutSeconds: TimeInterval
  private let now: () -> TimeInterval

  init(
    provider: Provider = SystemAXProvider(),
    timeoutSeconds: TimeInterval = AXTextInjector.defaultTimeoutSeconds,
    now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
  ) {
    self.provider = provider
    self.timeoutSeconds = max(0, timeoutSeconds)
    self.now = now
  }

  static func isExcluded(bundleID: String?) -> Bool {
    guard let bundleID = bundleID, !bundleID.isEmpty else { return false }
    let normalized = bundleID.lowercased()
    if excludedBundleIDs.contains(normalized) {
      return true
    }
    for prefix in excludedBundleIDPrefixes where normalized.hasPrefix(prefix) {
      return true
    }
    return false
  }

  @discardableResult
  func inject(
    text: String,
    targetPID: pid_t?,
    bundleID: String?,
    fallbackToClipboard: (FallbackReason) -> Void
  ) -> Outcome {
    let outcome = inject(text: text, targetPID: targetPID, bundleID: bundleID)
    if let reason = outcome.fallbackReason {
      fallbackToClipboard(reason)
    }
    return outcome
  }

  func inject(text: String, targetPID: pid_t?, bundleID: String?) -> Outcome {
    // Check deny-list first before any clock read or Accessibility IPC.
    if Self.isExcluded(bundleID: bundleID) {
      return .fallback(.excludedApp)
    }

    guard !text.isEmpty else {
      return .fallback(.emptyText)
    }

    guard let targetPID = targetPID, targetPID > 0 else {
      return .fallback(.missingTargetPID)
    }

    let deadline = now() + timeoutSeconds
    func remaining() -> TimeInterval { deadline - now() }

    guard provider.frontmostPID() == targetPID else {
      return .fallback(.targetMismatch)
    }

    let app = provider.appElement(for: targetPID)
    let focusedRemaining = remaining()
    guard focusedRemaining > 0 else {
      return .fallback(.deadlineExceeded)
    }

    let appTimeoutError = provider.setMessagingTimeout(app, timeoutSeconds: Float(focusedRemaining))
    guard appTimeoutError == .success else {
      return preWriteErrorFallback(appTimeoutError, defaultReason: .noFocusedElement)
    }

    guard remaining() > 0 else { return .fallback(.deadlineExceeded) }

    let focusedElement: AXUIElement
    switch provider.focusedElement(forApp: app) {
    case .value(let element):
      focusedElement = element
    case .error(let error):
      return preWriteErrorFallback(error, defaultReason: .noFocusedElement)
    }

    guard remaining() > 0 else { return .fallback(.deadlineExceeded) }

    // Verify the focused element belongs to the expected target process.
    switch provider.pid(of: focusedElement) {
    case .value(let elementPID):
      guard elementPID == targetPID else {
        return .fallback(.targetMismatch)
      }
    case .error(let error):
      return preWriteErrorFallback(error, defaultReason: .targetMismatch)
    }

    let roleRemaining = remaining()
    guard roleRemaining > 0 else {
      return .fallback(.deadlineExceeded)
    }

    let roleTimeoutError = provider.setMessagingTimeout(
      focusedElement, timeoutSeconds: Float(roleRemaining))
    guard roleTimeoutError == .success else {
      return preWriteErrorFallback(roleTimeoutError, defaultReason: .roleNotEditable)
    }

    guard remaining() > 0 else { return .fallback(.deadlineExceeded) }

    let role: String
    switch provider.role(of: focusedElement) {
    case .value(let value):
      role = value
    case .error(let error):
      return preWriteErrorFallback(error, defaultReason: .roleNotEditable)
    }
    guard Self.editableRoles.contains(role) else {
      return .fallback(.roleNotEditable)
    }

    let settableRemaining = remaining()
    guard settableRemaining > 0 else {
      return .fallback(.deadlineExceeded)
    }

    let settableTimeoutError = provider.setMessagingTimeout(
      focusedElement, timeoutSeconds: Float(settableRemaining))
    guard settableTimeoutError == .success else {
      return preWriteErrorFallback(settableTimeoutError, defaultReason: .attributeNotSettable)
    }

    guard remaining() > 0 else { return .fallback(.deadlineExceeded) }

    let isSettable: Bool
    switch provider.isSelectedTextSettable(focusedElement) {
    case .value(let value):
      isSettable = value
    case .error(let error):
      return preWriteErrorFallback(error, defaultReason: .attributeNotSettable)
    }
    guard isSettable else {
      return .fallback(.attributeNotSettable)
    }

    // Reverify focus immediately before the budget and write gate.
    guard provider.frontmostPID() == targetPID else {
      return .fallback(.targetMismatch)
    }

    let writeRemaining = remaining()
    guard writeRemaining > 0 else {
      return .fallback(.deadlineExceeded)
    }

    // Honor messaging timeout failure before issuing the selected-text write.
    let writeTimeoutError = provider.setMessagingTimeout(
      focusedElement, timeoutSeconds: Float(writeRemaining))
    guard writeTimeoutError == .success else {
      return preWriteErrorFallback(writeTimeoutError, defaultReason: .attributeNotSettable)
    }

    guard remaining() > 0 else { return .fallback(.deadlineExceeded) }

    let writeStatus = provider.setSelectedText(text, on: focusedElement)

    if writeStatus == .success {
      return .inserted
    }
    if Self.deterministicRejectionErrors.contains(writeStatus) {
      return .fallback(.rejected(writeStatus))
    }
    if writeStatus == .cannotComplete {
      return .indeterminate(.cannotComplete)
    }
    if remaining() <= 0 {
      return .indeterminate(.deadlineExceeded)
    }
    return .indeterminate(.unexpectedError)
  }

  private func preWriteErrorFallback(_ error: AXError, defaultReason: FallbackReason) -> Outcome {
    if Self.deterministicRejectionErrors.contains(error) {
      return .fallback(.rejected(error))
    }
    return .fallback(defaultReason)
  }
}
