// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import ApplicationServices
import Foundation

extension AXTextInjector {
  enum ProbeResult<Value> {
    case value(Value)
    case error(AXError)
  }
}
