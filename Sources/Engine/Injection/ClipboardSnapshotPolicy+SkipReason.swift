// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

extension ClipboardSnapshotPolicy {
  enum SkipReason: String, Equatable {
    case promisedFileFlavor = "promised_file_flavor"
    case sizeLimitExceeded = "size_limit_exceeded"
    case unreadableRepresentation = "unreadable_representation"
  }
}
