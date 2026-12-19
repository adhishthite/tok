// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AppKit
import ApplicationServices
import Foundation

struct SystemAXProvider: AXTextInjector.Provider {
  private let currentPIDProvider: (() -> pid_t?)?

  init(currentPID: (() -> pid_t?)? = nil) {
    self.currentPIDProvider = currentPID
  }

  func frontmostPID() -> pid_t? {
    if let currentPIDProvider = currentPIDProvider {
      return currentPIDProvider()
    }
    // NSWorkspace.frontmostApplication has no main-thread restriction in AppKit headers;
    // callers with a cached snapshot can also inject currentPID to avoid querying AppKit.
    return NSWorkspace.shared.frontmostApplication?.processIdentifier
  }

  func appElement(for pid: pid_t) -> AXUIElement {
    AXUIElementCreateApplication(pid)
  }

  func setMessagingTimeout(_ element: AXUIElement, timeoutSeconds: Float) -> AXError {
    AXUIElementSetMessagingTimeout(element, timeoutSeconds)
  }

  func pid(of element: AXUIElement) -> AXTextInjector.ProbeResult<pid_t> {
    var pid: pid_t = 0
    let error = AXUIElementGetPid(element, &pid)
    guard error == .success else { return .error(error) }
    return .value(pid)
  }

  func focusedElement(forApp app: AXUIElement) -> AXTextInjector.ProbeResult<AXUIElement> {
    var ref: CFTypeRef?
    let error = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &ref)
    guard error == .success else { return .error(error) }
    guard let anyRef = ref, CFGetTypeID(anyRef) == AXUIElementGetTypeID() else {
      return .error(.noValue)
    }
    return .value(anyRef as! AXUIElement)
  }

  func role(of element: AXUIElement) -> AXTextInjector.ProbeResult<String> {
    var ref: CFTypeRef?
    let error = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &ref)
    guard error == .success else { return .error(error) }
    guard let role = ref as? String else { return .error(.noValue) }
    return .value(role)
  }

  func isSelectedTextSettable(_ element: AXUIElement) -> AXTextInjector.ProbeResult<Bool> {
    var settable = DarwinBoolean(false)
    let error = AXUIElementIsAttributeSettable(
      element, kAXSelectedTextAttribute as CFString, &settable)
    guard error == .success else { return .error(error) }
    return .value(settable.boolValue)
  }

  func setSelectedText(_ text: String, on element: AXUIElement) -> AXError {
    AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFTypeRef)
  }
}
