// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import ApplicationServices
import Foundation

extension AXTextInjector {
  protocol Provider {
    func frontmostPID() -> pid_t?
    func appElement(for pid: pid_t) -> AXUIElement
    func setMessagingTimeout(_ element: AXUIElement, timeoutSeconds: Float) -> AXError
    func pid(of element: AXUIElement) -> ProbeResult<pid_t>
    func focusedElement(forApp app: AXUIElement) -> ProbeResult<AXUIElement>
    func role(of element: AXUIElement) -> ProbeResult<String>
    func isSelectedTextSettable(_ element: AXUIElement) -> ProbeResult<Bool>
    func setSelectedText(_ text: String, on element: AXUIElement) -> AXError
  }
}
