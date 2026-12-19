// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

extension AXTextInjector {
  /// Result of an attempted Accessibility selected-text insertion.
  /// - `inserted`: the target confirmed `kAXSelectedTextAttribute` write success.
  /// - `fallback(reason)`: no write was committed, or the target deterministically rejected it,
  ///   so falling back to clipboard paste is safe.
  /// - `indeterminate(reason)`: the write outcome is uncertain (such as `cannotComplete` or an
  ///   unexpected post-write error or timeout). Do not fall back to clipboard paste.
  enum Outcome: Equatable {
    case inserted
    case fallback(FallbackReason)
    case indeterminate(IndeterminateReason)

    var shouldFallbackToClipboard: Bool {
      fallbackReason != nil
    }

    var fallbackReason: FallbackReason? {
      if case .fallback(let reason) = self { return reason }
      return nil
    }
  }
}
