// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

extension ClipboardSnapshotPolicy {
  struct Representation: Equatable {
    let type: String
    let data: Data
  }
}
