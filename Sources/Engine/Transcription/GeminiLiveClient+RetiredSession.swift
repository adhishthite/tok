// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

extension GeminiLiveClient {
  /// A socket that was replaced right after its turn completed, kept open for a moment so the
  /// turn's trailing usageMetadata can still be read. Nothing else it sends is used.
  struct RetiredSession {
    let task: URLSessionWebSocketTask
    let turnToken: UUID
    var usageMeter: LiveUsageMeter
  }
}
