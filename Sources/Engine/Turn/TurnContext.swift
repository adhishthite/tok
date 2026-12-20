// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Everything about one turn that is fixed before its result arrives: where it is aimed, which
/// settings and prices it runs under, which live client heard it, and when its keys moved.
///
/// Main builds it. Each stage of the gesture returns a new value, and the finished one is handed
/// to sessionQueue by value, so the pipeline can never read a field that the next key-down has
/// already started to overwrite. There is one turn at a time.
struct TurnContext {
  /// The press this turn belongs to, the engine's capture generation.
  let turnID: UInt64
  /// The turn's identity at the live client and in history.
  private(set) var turnToken = UUID()
  /// The app in front at key-down, where the dictation is aimed.
  let target: FrontmostApp?
  let configuration: EngineConfiguration
  /// Prices and the experiment label as they were at key-down.
  let settings: HotSettings
  /// The client this turn streams to. A settings change replaces the engine's client only
  /// between turns, and a turn never looks at the replacement.
  let liveClient: GeminiLiveClient?

  // Key-down.
  let keyDownUptime: TimeInterval
  let keyDownEpoch: Double?
  let micStateAtKeydown: String?
  let msSincePrevCapture: Double?
  let socketStateAtKeydown: String?
  let socketAgeMs: Double?
  private(set) var inputDevice: String?
  private(set) var inputTransport: String?

  // Capture start.
  private(set) var captureStartMs: Double?
  private(set) var prerollMsUsed: Double?
  private(set) var startingNoticeShown = false

  // Key-up.
  private(set) var finishMode: String?
  private(set) var keyUpEpoch: Double?
  /// The instant of the physical release, the start of every latency this turn reports.
  private(set) var releaseUptime: TimeInterval = 0
  private(set) var eventQueueMs: Double = 0

  /// A turn at key-down.
  init(
    turnID: UInt64, target: FrontmostApp?, configuration: EngineConfiguration,
    settings: HotSettings, liveClient: GeminiLiveClient?, keyDownUptime: TimeInterval,
    keyDownEpoch: Double? = nil, micStateAtKeydown: String? = nil,
    msSincePrevCapture: Double? = nil, input: InputDeviceCatalog.Device? = nil
  ) {
    self.turnID = turnID
    self.target = target
    self.configuration = configuration
    self.settings = settings
    self.liveClient = liveClient
    self.keyDownUptime = keyDownUptime
    self.keyDownEpoch = keyDownEpoch
    self.micStateAtKeydown = micStateAtKeydown
    self.msSincePrevCapture = msSincePrevCapture
    inputDevice = input?.name
    inputTransport = input?.transport
    // Connection readiness at the same instant, through a brief lock scope on the client.
    let socket = keyDownEpoch == nil ? nil : liveClient?.socketStateAtKeydown
    socketStateAtKeydown = keyDownEpoch == nil ? nil : socket?.state ?? "closed"
    socketAgeMs = socket?.ageMs
  }

  /// The turn once audio is being recorded.
  func capturing(
    at uptime: TimeInterval, input: InputDeviceCatalog.Device?, prerollMsUsed: Double
  ) -> TurnContext {
    var copy = self
    copy.captureStartMs = (uptime - keyDownUptime) * 1000
    copy.inputDevice = input?.name
    copy.inputTransport = input?.transport
    copy.prerollMsUsed = prerollMsUsed
    return copy
  }

  /// The turn once the "Getting ready" pill was shown for it.
  func showingStartingNotice() -> TurnContext {
    var copy = self
    copy.startingNoticeShown = true
    return copy
  }

  /// The turn once its hold ended. `keyUpEpoch` stays nil for a turn cancelled while capturing.
  func finishing(
    _ mode: String, releaseUptime: TimeInterval = 0, keyUpEpoch: Double? = nil,
    eventQueueMs: Double = 0
  ) -> TurnContext {
    var copy = self
    copy.finishMode = mode
    copy.releaseUptime = releaseUptime
    copy.keyUpEpoch = keyUpEpoch
    copy.eventQueueMs = eventQueueMs
    return copy
  }
}
