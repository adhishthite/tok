// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

extension KeyPressDispatcher {
  enum Outcome: Equatable {
    case dispatched
    case cancelled
    case failed
  }
}
