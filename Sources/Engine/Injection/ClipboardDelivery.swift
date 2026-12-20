// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// The clipboard route to the destination app. DictationEngine decides whether to take it, and
/// a test replaces all of it, so no test can touch this Mac's clipboard or post a key.
struct ClipboardDelivery {
  enum Decision { case paste, copy, cancel }
  var prepare: () -> Void = { TextInjector.prepareClipboard() }
  var awaitPrepared: (_ completion: @escaping (_ ready: ClipboardReadiness) -> Void) -> Void = {
    TextInjector.awaitPreparedClipboard(completion: $0)
  }
  var paste:
    (
      _ text: String, _ restorePrevious: Bool, _ completionSound: Bool, _ appendSpace: Bool,
      _ shouldDispatch: @escaping () -> Decision
    ) -> TextInjector.InjectionResult = {
      TextInjector.inject(
        text: $0, restorePreviousClipboard: $1, completionSound: $2, appendSpace: $3,
        shouldDispatch: $4)
    }
  var copyOnly: (_ text: String, _ appendSpace: Bool) -> Bool = {
    TextInjector.copyOnly(text: $0, appendSpace: $1)
  }
}
