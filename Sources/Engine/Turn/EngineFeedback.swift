// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

public protocol DictationEngineDelegate: AnyObject, Sendable {
  func engineDidEmit(_ event: EngineEvent)
}

public enum EngineEvent: Sendable {
  case ready, starting, locked, processing, busy, hidden, microphoneReleased
  case listening(lockAfter: TimeInterval?)
  case failure(String)
  case success(String)
  /// The user stopped the turn: neither a success nor a failure.
  case cancelled
  case liveText(String)
  case audioLevel(Double)
  case captureStarted(pid: Int32?, followFocus: Bool)
  case turnSettled(TurnRecord)
  case diagnostic(String)
  /// A history write failed, or recovered (nil).
  case historyError(String?)
  /// Progress between `processing` and the end of the turn.
  case processingStatus(String)
}
