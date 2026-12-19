// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

extension KeyPressDispatcher {
  struct PendingDispatch {
    let id: UUID
    var phase: Phase
    var cancelled: Bool
    let syntheticModifierDown: Bool
    let shouldPost: () -> Bool
    let postKeyDown: () -> Bool
    let postKeyUp: () -> Void
    let postModifierRelease: () -> Void
    let completion: (Outcome) -> Void
  }
}
