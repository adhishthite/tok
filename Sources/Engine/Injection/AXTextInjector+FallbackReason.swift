// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import ApplicationServices
import Foundation

extension AXTextInjector {
  enum FallbackReason: Equatable {
    case excludedApp
    case emptyText
    case missingTargetPID
    case targetMismatch
    case deadlineExceeded
    case noFocusedElement
    case roleNotEditable
    case attributeNotSettable
    case rejected(AXError)

    var label: String {
      switch self {
      case .excludedApp: return "excluded_app"
      case .emptyText: return "empty_text"
      case .missingTargetPID: return "missing_target_pid"
      case .targetMismatch: return "target_mismatch"
      case .deadlineExceeded: return "deadline_exceeded"
      case .noFocusedElement: return "no_focused_element"
      case .roleNotEditable: return "role_not_editable"
      case .attributeNotSettable: return "attribute_not_settable"
      case .rejected(let error): return "ax_error_\(error.rawValue)"
      }
    }
  }
}
