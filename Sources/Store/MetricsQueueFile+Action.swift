// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

extension MetricsQueueFile {
  enum Action: Sendable {
    case load
    case append(Data)
    case delete
  }
}
