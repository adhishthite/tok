// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

extension KeyPressDispatcher {
  enum Phase: Equatable {
    case pending
    case sendingKeyDown
    case keyDownSent
    case finishing
  }
}
