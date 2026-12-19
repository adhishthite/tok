// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import ApplicationServices
import Foundation

@testable import TokEngine

final class FakeAXProvider: AXTextInjector.Provider {
  var pid: pid_t? = 4242
  var elementPIDResult: AXTextInjector.ProbeResult<pid_t> = .value(4242)
  var focusedResult: AXTextInjector.ProbeResult<AXUIElement> = .value(
    AXUIElementCreateApplication(4242))
  var roleResult: AXTextInjector.ProbeResult<String> = .value(kAXTextFieldRole as String)
  var settableResult: AXTextInjector.ProbeResult<Bool> = .value(true)
  var setSelectedTextStatus: AXError = .success
  var messagingTimeoutStatuses: [AXError] = []

  var calls: [String] = []
  var recordedTimeouts: [Float] = []
  var writtenTexts: [String] = []

  var onFrontmostPID: ((Int) -> Void)?
  var onFocusedElement: (() -> Void)?
  var onElementPID: (() -> Void)?
  var onRole: (() -> Void)?
  var onSettable: (() -> Void)?
  var onSetSelectedText: (() -> Void)?
  var onSetMessagingTimeout: ((Int) -> Void)?

  private var frontmostCalls = 0
  private var timeoutCalls = 0

  func frontmostPID() -> pid_t? {
    frontmostCalls += 1
    calls.append("frontmostPID")
    onFrontmostPID?(frontmostCalls)
    return pid
  }

  func appElement(for pid: pid_t) -> AXUIElement {
    calls.append("appElement")
    return AXUIElementCreateApplication(pid)
  }

  func setMessagingTimeout(_ element: AXUIElement, timeoutSeconds: Float) -> AXError {
    calls.append("setMessagingTimeout")
    recordedTimeouts.append(timeoutSeconds)
    let index = timeoutCalls
    timeoutCalls += 1
    onSetMessagingTimeout?(timeoutCalls)
    if index < messagingTimeoutStatuses.count {
      return messagingTimeoutStatuses[index]
    }
    return .success
  }

  func pid(of element: AXUIElement) -> AXTextInjector.ProbeResult<pid_t> {
    calls.append("pid")
    onElementPID?()
    return elementPIDResult
  }

  func focusedElement(forApp app: AXUIElement) -> AXTextInjector.ProbeResult<AXUIElement> {
    calls.append("focusedElement")
    onFocusedElement?()
    return focusedResult
  }

  func role(of element: AXUIElement) -> AXTextInjector.ProbeResult<String> {
    calls.append("role")
    onRole?()
    return roleResult
  }

  func isSelectedTextSettable(_ element: AXUIElement) -> AXTextInjector.ProbeResult<Bool> {
    calls.append("isSelectedTextSettable")
    onSettable?()
    return settableResult
  }

  func setSelectedText(_ text: String, on element: AXUIElement) -> AXError {
    calls.append("setSelectedText")
    writtenTexts.append(text)
    onSetSelectedText?()
    return setSelectedTextStatus
  }
}
