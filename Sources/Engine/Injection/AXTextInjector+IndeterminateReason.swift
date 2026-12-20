// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

extension AXTextInjector {
  enum IndeterminateReason: String, Equatable {
    case cannotComplete = "cannot_complete"
    case deadlineExceeded = "deadline_exceeded"
    case unexpectedError = "unexpected_error"
  }
}
