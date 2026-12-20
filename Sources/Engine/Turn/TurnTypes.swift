// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

extension DictationEngine {
  /// Where a settled transcript goes. The app pastes. `sink` is for the latency harness: it gets
  /// the final text on sessionQueue, with no clipboard, Cmd-V or frontmost-app check.
  public enum Delivery {
    case paste
    case sink((String) -> Void)
  }

  enum TurnOutcome {
    case transcript(TurnTranscript)
    /// The model heard nothing and the clip's energy agrees: not an error, and no fallback.
    case empty(audioDuration: Double)
    case failure(Error)

    static func success(
      text: String, transport: String, firstTokenMs: Double, roundtripMs: Double,
      audioDuration: Double, keyUpTime: TimeInterval, captureFinalizeMs: Double,
      fallbackReason: String?, isLiveRoute: Bool, inputTokens: Int?, outputTokens: Int?
    ) -> TurnOutcome {
      .transcript(
        TurnTranscript(
          text: text, transport: transport, firstTokenMs: firstTokenMs, roundtripMs: roundtripMs,
          audioDuration: audioDuration, keyUpTime: keyUpTime, captureFinalizeMs: captureFinalizeMs,
          fallbackReason: fallbackReason, isLiveRoute: isLiveRoute, inputTokens: inputTokens,
          outputTokens: outputTokens))
    }
  }
}

/// The winning route's transcript and the figures its history row needs.
struct TurnTranscript {
  var text: String
  let transport: String
  let firstTokenMs, roundtripMs, audioDuration: Double
  let keyUpTime: TimeInterval
  let captureFinalizeMs: Double
  let fallbackReason: String?
  let isLiveRoute: Bool
  let inputTokens, outputTokens: Int?
  var postProcessing: PostProcessingMetrics = .off
}

/// Why a transcript went to the clipboard instead of the destination.
enum CopyReason: String {
  case secureInput = "Copied. Press ⌘V outside the password field."
  case cancelled = "Cancelled. Copied to clipboard. Press ⌘V to paste."
  case accessibilityRevoked = "Copied. Accessibility access is off. Press ⌘V to paste."
  case focusChanged = "Copied. Focus changed. Press ⌘V to paste."
}

/// How one delivery attempt ended. `unconfirmed`: Accessibility could not say if the text went in.
struct DeliveryReport {
  var injected = false
  var latencyMs: Double = 0
  var error: String?
  var copied: CopyReason?
  var unconfirmed = false
  var outcome: String {
    if injected { return "dispatched" }
    return unconfirmed ? "unconfirmed" : error == nil ? "copied" : "failed"
  }
}

/// What a live settings change replaces together, copied out whole under `liveClientLock`.
struct LiveRoute {
  let configuration: EngineConfiguration
  let client: GeminiLiveClient?
  let history: HistoryStore?
}

enum TurnDeadline {
  static func budget(fallbackTimeout: Double) -> Double { max(10, min(30, fallbackTimeout + 10)) }
  static func remaining(budget: Double, elapsed: Double) -> Double { max(0, budget - elapsed) }
}

/// The configuration a running engine re-reads per use. Read only keys whose scope in
/// SettingCatalog is `.hot` through it: the others need a reconnect or a restart.
@dynamicMemberLookup
public struct HotSettings {
  private let configuration: EngineConfiguration
  init(_ configuration: EngineConfiguration) { self.configuration = configuration }
  public subscript<Value>(dynamicMember key: KeyPath<EngineConfiguration, Value>) -> Value {
    configuration[keyPath: key]
  }

  func transcriptionCostUSD(inputTokens: Int, outputTokens: Int, isLiveRoute: Bool) -> Double {
    let input = isLiveRoute ? configuration.liveInputPricePer1M : configuration.restInputPricePer1M
    let output =
      isLiveRoute ? configuration.liveOutputPricePer1M : configuration.restOutputPricePer1M
    return (Double(inputTokens) * input + Double(outputTokens) * output) / 1_000_000.0
  }
}

/// What is fixed about a turn before its result arrives. Main builds it in stages, each a new
/// value, and hands the last one to sessionQueue, so the next key-down cannot overwrite it.
struct TurnContext {
  /// The engine's capture generation.
  let turnID: UInt64
  /// The turn's identity at the live client and in history.
  let turnToken = UUID()
  let target: FrontmostApp?
  let configuration: EngineConfiguration
  /// Prices and the experiment label as they were at key-down.
  let settings: HotSettings
  let liveClient: GeminiLiveClient?
  let keyDownUptime: TimeInterval
  var keyDownEpoch: Double?
  var micStateAtKeydown: String?
  var msSincePrevCapture: Double?
  var socket: (state: String, ageMs: Double?)?
  var input: InputDeviceCatalog.Device?
  var captureStartMs, prerollMsUsed: Double?
  var startingNoticeShown = false
  var finishMode: String?
  var keyUpEpoch: Double?
  /// The physical release, the start of every latency this turn reports.
  var releaseUptime: TimeInterval = 0
  var eventQueueMs: Double = 0
  var socketStateAtKeydown: String? { keyDownEpoch == nil ? nil : socket?.state ?? "closed" }

  private func with(_ change: (inout TurnContext) -> Void) -> TurnContext {
    var copy = self
    change(&copy)
    return copy
  }
  func showingStartingNotice() -> TurnContext { with { $0.startingNoticeShown = true } }
  func capturing(at uptime: TimeInterval, input: InputDeviceCatalog.Device?, prerollMsUsed: Double)
    -> TurnContext
  {
    with {
      $0.captureStartMs = (uptime - keyDownUptime) * 1000
      ($0.input, $0.prerollMsUsed) = (input, prerollMsUsed)
    }
  }
  /// `keyUpEpoch` stays nil for a turn cancelled while capturing.
  func finishing(
    _ mode: String, releaseUptime: TimeInterval = 0, keyUpEpoch: Double? = nil,
    eventQueueMs: Double = 0
  ) -> TurnContext {
    with {
      ($0.finishMode, $0.releaseUptime) = (mode, releaseUptime)
      ($0.keyUpEpoch, $0.eventQueueMs) = (keyUpEpoch, eventQueueMs)
    }
  }
}

/// What a finishing turn measured about itself. sessionQueue-only, replaced whole for each turn.
struct TurnEvidence {
  var audioSeconds, peakDb: Double?
  var speechFrames: Int?
  var onsetDb: Double?
  var finalize: CaptureFinalizeStats?
  var captureFinalizeMs: Double = 0
  var settlePath: String?
  var firstInterimMs: Double?
  var reconnectedDuringTurn: Bool?
  var roundTrip:
    (lastSendMs: Double?, firstMsgMs: Double?, finalMs: Double?, turnCompleteMs: Double?)?
  var hedgeFired = false
  var hedgeWinner: String?
}

extension TurnRecord {
  /// A row with everything the turn knows about itself. A figure nobody measured stays NULL:
  /// a cancelled hold has no `levels`, and only a turn that reached the arbiter has a `race`.
  static func make(
    _ outcome: String, turn: TurnContext, evidence: TurnEvidence, levels: Bool, race: Bool,
    result: TurnTranscript?
  ) -> TurnRecord {
    let config = turn.configuration
    let (stats, trip) = (evidence.finalize, evidence.roundTrip)
    return TurnRecord(
      outcome: outcome, transport: result?.transport,
      model: result.map { $0.isLiveRoute ? config.geminiLiveModel : config.geminiModel },
      isLiveRoute: result?.isLiveRoute, fallbackReason: result?.fallbackReason,
      audioSeconds: result?.audioDuration ?? evidence.audioSeconds,
      firstTokenMs: result.flatMap { $0.firstTokenMs > 0 ? $0.firstTokenMs : nil },
      roundtripMs: result?.roundtripMs,
      captureFinalizeMs: result?.captureFinalizeMs ?? (race ? evidence.captureFinalizeMs : nil),
      languageCodes: config.languageCodes.joined(separator: ","),
      smartMode: config.smartTranscription, vadMode: config.vadMode,
      appBundleId: turn.target?.bundleIdentifier, appName: turn.target?.name,
      inputDevice: turn.input?.name, inputTransport: turn.input?.transport,
      peakDb: levels ? evidence.peakDb : nil, speechFrames: levels ? evidence.speechFrames : nil,
      settlePath: evidence.settlePath, finishMode: turn.finishMode,
      eventQueueMs: levels ? turn.eventQueueMs : nil, captureStartMs: turn.captureStartMs,
      firstInterimMs: evidence.firstInterimMs, keyDownEpoch: turn.keyDownEpoch,
      keyUpEpoch: turn.keyUpEpoch, experimentTag: turn.settings.experimentTag,
      micStateAtKeydown: turn.micStateAtKeydown, msSincePrevCapture: turn.msSincePrevCapture,
      prerollMsUsed: turn.prerollMsUsed, startingNoticeShown: turn.startingNoticeShown,
      onsetDb: evidence.onsetDb, finalizeExit: stats?.exit, finalizeDrainMs: stats?.drainMs,
      trailWaitMs: stats?.trailWaitMs, bankedQuietMs: stats?.bankedQuietMs,
      quietResets: stats?.quietResets, trailPeakDb: stats?.trailPeakDb,
      noiseFloorDb: stats?.noiseFloorDb, quietThresholdDb: stats?.quietThresholdDb,
      socketStateAtKeydown: turn.socketStateAtKeydown, socketAgeMs: turn.socket?.ageMs,
      reconnectedDuringTurn: evidence.reconnectedDuringTurn,
      hedgeFired: race ? evidence.hedgeFired : nil, hedgeWinner: evidence.hedgeWinner,
      commitToLastSendMs: trip?.lastSendMs, commitToFirstMsgMs: trip?.firstMsgMs,
      commitToFinalMs: trip?.finalMs, commitToTurnCompleteMs: trip?.turnCompleteMs)
  }
}
