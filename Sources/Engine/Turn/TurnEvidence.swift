// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// What a finishing turn measured about itself. sessionQueue-only. A new turn assigns a fresh
/// value, so no field can carry over from the turn before it.
struct TurnEvidence {
  // The clip, from the capture that just ended.
  var audioSeconds: Double?
  var peakDb: Double?
  var speechFrames: Int?
  var onsetDb: Double?
  var finalize: CaptureFinalizeStats?
  var captureFinalizeMs: Double = 0
  // The live route.
  var settlePath: String?
  var firstInterimMs: Double?
  var reconnectedDuringTurn: Bool?
  var commitToLastSendMs: Double?
  var commitToFirstMsgMs: Double?
  var commitToFinalMs: Double?
  var commitToTurnCompleteMs: Double?
  // The race between the routes.
  var hedgeFired = false
  var hedgeWinner: String?
}
