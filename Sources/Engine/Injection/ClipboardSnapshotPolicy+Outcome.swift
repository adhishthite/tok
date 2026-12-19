// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

extension ClipboardSnapshotPolicy {
  enum Outcome<Snapshot> {
    case captured(Snapshot)
    case empty
    case skipped(reason: SkipReason)

    var isRestorable: Bool {
      switch self {
      case .captured, .empty:
        return true
      case .skipped:
        return false
      }
    }
  }
}

extension ClipboardSnapshotPolicy.Outcome: Equatable where Snapshot: Equatable {}
