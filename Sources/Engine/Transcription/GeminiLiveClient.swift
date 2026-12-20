// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AVFoundation
import AppKit
import AudioToolbox
import Carbon
import CoreAudio
import Foundation
import IOKit
import Network
import SQLite3

final class GeminiLiveClient: NSObject, URLSessionWebSocketDelegate {
  let apiKey: String
  private let model: String
  var webSocketTask: URLSessionWebSocketTask?
  var urlSession: URLSession!

  let lock = NSLock()
  private var connectedState = false
  var readyState = false
  var connectionID: UInt64 = 0
  /// The connection epoch whose failure was already handled. One dead socket reports itself
  /// through its error message, its send and receive callbacks, and its own cancellation, and
  /// only the first of them counts. Under `lock`.
  private var failedConnectionID: UInt64?
  var turnID: UInt64 = 0
  var turnOpen = false
  var turnHasAudioGap = false
  var rotateWhenIdle = false
  private var reconnectEnabled = true
  /// True while the client sleeps with no socket: an idle session ended, the Mac slept, or the
  /// screen locked. wakeIfParked() leaves this state, so an idle app opens no sockets.
  private(set) var parked = false
  /// The handshake in flight is leaving the parked state. A turn may commit behind it: the
  /// turn's audio waits in pendingWrites until setupComplete.
  private var wakingFromPark = false
  /// Set at retirement or shutdown and never cleared. No connect creates a task afterwards.
  private var isShutDown = false
  /// Serializes task creation with the session invalidation in shutdown(), because URLSession
  /// raises an exception for a task created on an invalidated session.
  private let taskCreationLock = NSLock()
  let sendQueue = DispatchQueue(label: "com.adhishthite.tok.send", qos: .userInitiated)
  private var turnWrites = DispatchGroup()

  var pendingWrites: [PendingWrite] = []
  private var pendingWriteBytes = 0
  private var nextWriteID: UInt64 = 0
  var writeTransport: (URLSessionWebSocketTask, String, @escaping (Error?) -> Void) -> Void = {
    task, text, completion in
    task.send(.string(text), completionHandler: completion)
  }
  private var writeInFlight = false
  private var turnSentAnyMessage = false
  var writeDeadline: DispatchWorkItem?
  /// Test seam: when set, connect() hands the new task and its epoch here instead of
  /// resuming the task, sending setup, and listening, so a connect opens no socket.
  var connectTransport: ((URLSessionWebSocketTask, UInt64) -> Void)?
  private static let maxPendingWriteBytes = 256 * 1024
  private static let maxPendingWriteAge = 3.0
  /// The documented maximum for one live transcription session.
  static let sessionLimitSeconds = 600.0
  /// Age at which a session is given up so a turn never starts near the limit: parked when
  /// idle, replaced after the turn when one is open.
  static let sessionRotationSeconds = 480.0
  /// The service closes a session after at most 120 s without traffic. One that is still open
  /// past that lost its close frame, so it is parked instead of failing the next turn.
  static let idleParkSeconds = 130.0
  /// How long a socket replaced after its turn keeps listening for trailing usageMetadata.
  static let retiredUsageGraceSeconds = 0.75
  private var sessionEstablishedAt: TimeInterval = 0
  private var sessionRotationWorkItem: DispatchWorkItem?
  private(set) var idleParkWorkItem: DispatchWorkItem?
  var lastSocketActivityAt: TimeInterval = 0
  /// Sockets in their usage grace window, by connection epoch. Under `lock`.
  private var retiredSessions: [UInt64: RetiredSession] = [:]
  /// Why the in-flight connect attempt was started (startup, rotation, reconnect, wake,
  /// turn_reset).
  /// Read back once the handshake completes so the single "session ready" line can name
  /// it, instead of a separate "connecting" line logged per attempt.
  var pendingConnectReason = "startup"
  var isConnected: Bool {
    lock.lock()
    defer { lock.unlock() }
    return connectedState
  }
  var isReady: Bool {
    lock.lock()
    defer { lock.unlock() }
    return readyState
  }
  /// Connection readiness and session age at the instant of a key-down: "ready" with the
  /// socket's age when a session is established, "connecting" while a handshake is in
  /// flight, "parked" while sleeping until the next turn, "closed" otherwise. A brief lock
  /// scope; callers on main must never do more.
  var socketStateAtKeydown: (state: String, ageMs: Double?) {
    lock.lock()
    defer { lock.unlock() }
    if readyState {
      return ("ready", (ProcessInfo.processInfo.systemUptime - sessionEstablishedAt) * 1000.0)
    }
    if webSocketTask != nil { return ("connecting", nil) }
    return (parked ? "parked" : "closed", nil)
  }
  // Whether the socket identity changed (a new connection was established) or was lost
  // while the current turn was open. Reset in startNewTurn; set in connect() and
  // connectionFailed(), both already under `lock`. Read via lastConnectionChangedDuringTurn
  // after settle, the same pattern as lastSettlePath.
  private var turnConnectionChanged = false
  var lastConnectionChangedDuringTurn: Bool {
    lock.lock()
    defer { lock.unlock() }
    return turnConnectionChanged
  }
  // Round-trip split from commit to each network milestone the turn passes, all ms. Each is
  // set at most once per turn, at the moment the event lands, under `lock`; startNewTurn
  // resets them. Read via lastRoundTrip after settle, the same pattern as lastSettlePath.
  private var commitToLastSendMs: Double?
  private var commitToFirstMsgMs: Double?
  private var commitToFinalMs: Double?
  private var commitToTurnCompleteMs: Double?
  var lastRoundTrip:
    (lastSendMs: Double?, firstMsgMs: Double?, finalMs: Double?, turnCompleteMs: Double?)
  {
    lock.lock()
    defer { lock.unlock() }
    return (commitToLastSendMs, commitToFirstMsgMs, commitToFinalMs, commitToTurnCompleteMs)
  }
  /// Seconds left before the current session reaches the documented limit, or nil when
  /// no session is established.
  var sessionRemainingSeconds: Double? {
    lock.lock()
    defer { lock.unlock() }
    guard readyState, sessionEstablishedAt > 0 else { return nil }
    return Self.sessionLimitSeconds - (ProcessInfo.processInfo.systemUptime - sessionEstablishedAt)
  }
  var canCommitTurn: Bool {
    lock.lock()
    defer { lock.unlock() }
    return canCommitLocked
  }
  /// Whether the open turn can still finish on this connection. A quick turn can end before the
  /// handshake that its key-down started; the commit then waits behind the queued audio, and
  /// the engine's fallback timeout bounds that wait. Caller holds `lock`.
  private var canCommitLocked: Bool {
    turnOpen && !turnHasAudioGap && (readyState || (wakingFromPark && !pendingWrites.isEmpty))
  }

  // SMART transcription keeps text context across the turns of one session: every finalized
  // transcription restates the whole session so far, not only the current turn, and only a
  // new connection clears it. These three track that context per connection, under `lock`,
  // and matter only when usesSmartSessionContext is true.
  /// True once a SMART turn has used the current connection: a write of that turn's audio
  /// or activity reached this socket, or the socket delivered a non-empty finalized
  /// transcription, whether or not a turn was open to consume it. Either way the server may
  /// now hold text it would restate in the next turn's finals.
  var sessionUsedBySmartTurn = false
  /// The server's cumulative text as of the last turn that completed on this connection.
  var sessionCommittedTranscript = ""
  /// The last finalized text of the current turn as the server sent it, trimmed, before any
  /// earlier-turn prefix is removed.
  var turnLastCumulativeServerFinal: String?

  var currentTurnText: String = ""
  // Multi-segment transcript accumulator. The server's VAD closes a speech segment at every
  // pause: the finished segment arrives as a finalized transcription, then the NEXT segment's
  // interim text starts empty - so treating any single message as "the whole turn so far"
  // wipes every earlier segment (pause mid-utterance -> first sentence lost). Finalized
  // segments accumulate in committedTranscript; interimTranscript holds only the in-progress
  // segment; currentTurnText is always their merge.
  var committedTranscript: String = ""
  var interimTranscript: String = ""
  /// The last finalized SMART transcription carried no text, which is how the service says the
  /// spoken edit emptied the document ("Delete everything"). The turn then settles as empty
  /// text. Any later non-empty transcription clears it.
  private var authoritativeEmptyFinal = false
  private var firstTokenLatencyMs: Double = 0
  var turnCommitTime: CFAbsoluteTime = 0
  // When the turn's audio window opened, which is also when the manual activityStart goes
  // out. firstTokenLatencyMs is measured from COMMIT and stays 0 whenever text arrived
  // during the hold, so it cannot answer how fast the service started transcribing.
  private var turnStartTime: CFAbsoluteTime = 0
  private var firstInterimLatencyMs: Double = 0
  private var completedFirstInterimMs: Double?
  private var lastTokenReceivedTime: CFAbsoluteTime = 0
  private var lastPostCommitTokenTime: CFAbsoluteTime? = nil
  // Set when a FINAL transcription arrives post-commit; cleared if a later interim shows
  // more content is still streaming in.
  private var lastPostCommitFinalTime: CFAbsoluteTime? = nil

  // API-metered token usage for the current session and turn. Under `lock`.
  var usageMeter = LiveUsageMeter()
  private var completedUsage: LiveTokenUsage?
  /// The caller's identity for the current turn, and the same token once that turn delivered
  /// live text. Usage that arrives later is reported under the second one only, so a turn that
  /// was abandoned or settled by the backup route never claims Live tokens.
  private var turnToken = UUID()
  private var completedTurnToken: UUID?

  /// API-reported usage for the current/most recent turn, or nil if the server reported
  /// nothing new this turn (caller falls back to a duration-based estimate).
  var lastTurnUsage: LiveTokenUsage? {
    lock.lock()
    defer { lock.unlock() }
    return hasFiredTurnCompletion ? completedUsage : usageMeter.turnUsage
  }

  /// Milliseconds from turn start to the first transcript text of any kind, or nil when the
  /// service sent none. Read after the turn completes, the same way as lastTurnUsage.
  var lastTurnFirstInterimMs: Double? {
    lock.lock()
    defer { lock.unlock() }
    if hasFiredTurnCompletion { return completedFirstInterimMs }
    return firstInterimLatencyMs > 0 ? firstInterimLatencyMs : nil
  }

  /// Records one usageMetadata payload. Usage can trail the turn it belongs to: while the
  /// completed turn is still the latest one its record is refreshed, and the return value is
  /// what the owner of that turn still has to be told. Caller holds `lock`.
  private func recordUsageLocked(_ usage: [String: Any]) -> (token: UUID, usage: LiveTokenUsage)? {
    usageMeter.record(usage)
    guard hasFiredTurnCompletion, let refreshed = usageMeter.turnUsage, refreshed != completedUsage
    else { return nil }
    completedUsage = refreshed
    return completedTurnToken.map { ($0, refreshed) }
  }

  /// The same for a socket in its grace window. Everything but usageMetadata is ignored, and
  /// the count goes to the turn that socket served, whatever turn is open now. Caller holds
  /// `lock`.
  private func recordRetiredUsageLocked(_ message: [String: Any], epoch: UInt64) -> (
    token: UUID, usage: LiveTokenUsage
  )? {
    guard var session = retiredSessions[epoch],
      let usage = message["usageMetadata"] as? [String: Any]
    else { return nil }
    let before = session.usageMeter.turnUsage
    session.usageMeter.record(usage)
    retiredSessions[epoch] = session
    guard let after = session.usageMeter.turnUsage, after != before else { return nil }
    if session.turnToken == turnToken, hasFiredTurnCompletion { completedUsage = after }
    return (session.turnToken, after)
  }
  // Which settlement rule ended the last turn - the mechanism WS_ENDPOINT_ALIGNED changes,
  // recorded per turn in history. Under `lock`; read via lastSettlePath after completion
  // (same pattern as lastTurnUsage).
  private var settlePathValue: String?
  var lastSettlePath: String? {
    lock.lock()
    defer { lock.unlock() }
    return settlePathValue
  }
  var commitWritesComplete = false
  var commitWritesCompletedAt: Double = 0
  private var serverCompletionReceived = false
  /// commitTurn() was called for the open turn, possibly before beginCommit can run.
  private var commitRequested = false
  // Hybrid VAD only, all under `lock`. The service can finalize text while the key is still held.
  /// What was sent this turn, to tell whether anything was said after a final.
  private var speechTracker = LiveSpeechTracker()
  /// Where in the sent audio the latest final arrived during the hold. Nil when none did, or
  /// when interim text since then shows that speech continued.
  private var holdFinalPosition: Int?
  /// The service completed a turn of its own before it answered the commit, so the next final
  /// opens a new one.
  private var serverSegmentEnded = false
  /// Decided once at commit: the text finalized during the hold already covers everything said.
  private var holdFinalIsComplete = false
  /// Decided once at commit: speech followed the latest final, or only interim text covers it, so
  /// the text so far must not be pasted on its own.
  private var speechAwaitsFinal = false
  var isCommitting: Bool = false
  var hasFiredTurnCompletion: Bool = false
  var turnCompletion:
    ((Result<(text: String, firstTokenMs: Double, totalMs: Double), Error>) -> Void)?
  var onLiveTextUpdate: ((String) -> Void)?
  /// Called once when consecutive key rejections stop the reconnect loop.
  var onAuthRejected: (() -> Void)?
  /// Called once when the service keeps refusing the session setup (model, languages or
  /// vocabulary) and the client stops trying.
  var onSetupRejected: (() -> Void)?
  /// Usage that arrived after its turn already completed, possibly on a socket that has since
  /// been replaced. Raw API counts, nil when not reported. Never called under `lock`.
  var onTrailingUsageUpdate:
    ((_ turnToken: UUID, _ inputTokens: Int?, _ outputTokens: Int?) -> Void)?
  /// Connection lifecycle telemetry: fired for a connect attempt, a lost
  /// connection, or an explicit close. Never called under `lock`. The receiver (History,
  /// through DictationEngine) writes asynchronously on its own queue, so this never blocks
  /// whichever thread the event happened on.
  var onConnectionEvent: ((_ kind: String, _ turnOpen: Bool, _ socketAgeS: Double?) -> Void)?
  private let smartTranscription: Bool
  let languageCodes: [String]
  private let customVocabulary: [String]
  private let vadMode: String
  private let vadSilenceMs: Int
  let endpointAligned: Bool

  // Conversational models always run with server VAD disabled (their setup hard-codes it);
  // transcribe models do so when VAD_MODE=manual. Either way the client must bracket each
  // turn with explicit activityStart/activityEnd signals.
  private var usesManualActivity: Bool {
    !ModelCapabilities.isDedicatedSTT(model) || vadMode == "manual"
  }

  /// Experimental arm (VAD_MODE=hybrid): server speech detection stays on, so text can be final
  /// before the key is released, and the release is signalled with audioStreamEnd alone.
  private var usesHybridVad: Bool { ModelCapabilities.isDedicatedSTT(model) && vadMode == "hybrid" }

  /// Whether an explicit end signal owes this client an authoritative final, so that interim
  /// text gets the longer wait before it is trusted.
  private var expectsFinalAfterCommit: Bool { usesManualActivity || usesHybridVad }

  // Only the transcribe model in SMART mode carries text from one turn into the next.
  // VERBATIM finals cover the current segment alone, so those sessions are reused as before.
  private var usesSmartSessionContext: Bool {
    ModelCapabilities.isDedicatedSTT(model) && smartTranscription
  }

  // Event-driven settlement timers for transcribe-model turn completion (see commitTurn/attemptSettle).

  private static let settleMinPostCommitWait: Double = 0.35
  private static let settleQuietWindow: Double = 0.25
  // With manual activity signaling the server owes an authoritative FINAL inputTranscription
  // after activityEnd. Interims are documented as "speculative partial hypotheses", so in
  // manual mode the interim-quiet fallback waits longer (don't paste speculation while the
  // final is still processing), and an observed final settles after only a short grace in
  // case a second segment's final is right behind it.
  private static let settleFinalGrace: Double = 0.15
  private static let settleInterimQuietManual: Double = 0.60
  private static let settleInitialWaitWithoutTokens: Double = 0.90
  private static let settleMaxWait: Double = 2.20
  // Settlement and deadlines use monotonic time; keep the existing scheduling allowance.
  private static let settleTimerCushion: Double = 0.01
  let settleQueue = DispatchQueue(label: "com.adhishthite.tok.settle")
  // reschedulable: initial-wait-without-tokens, then quiet-window checks
  private var settleWorkItem: DispatchWorkItem?
  private var settleMaxWorkItem: DispatchWorkItem?  // fixed hard ceiling check
  private var reconnectWorkItem: DispatchWorkItem?
  /// Whether a reconnect is waiting out its backoff. Caller holds `lock`.
  var hasPendingReconnect: Bool { reconnectWorkItem != nil }
  private var reconnectAttempts: Int = 0
  // A rejected key fails every attempt the same way, so retrying it forever only burns
  // battery. Count consecutive rejections and stop; an explicit connect() starts over.
  private static let maxAuthRejections = 3
  private var authRejectionCount = 0
  private var lastCloseIndicatedRejection = false
  /// Category of the current socket's close-frame reason, from closeReasonCategory. Nil
  /// until a close frame arrives. Guarded by `lock`.
  private var lastCloseReasonCategory: String?
  private var lastCloseCode: Int?
  // A setup the service refuses fails the same way every time. One retry is allowed, without
  // the custom vocabulary when some was sent; a second refusal stops the live route. An
  // explicit connect() starts over.
  private static let maxSetupRejections = 2
  private var setupRejectionCount = 0
  private var setupErrorReceived = false
  private var vocabularyOmitted = false

  init(
    apiKey: String,
    model: String = ModelCatalog.defaultLiveModel,
    smartTranscription: Bool = true,
    languageCodes: [String] = ["en-IN", "hi-IN", "mr-IN"],
    customVocabulary: [String] = [],
    vadMode: String = "manual",
    vadSilenceMs: Int = 1500,
    endpointAligned: Bool = true
  ) {
    self.apiKey = apiKey
    self.model = model
    self.smartTranscription = smartTranscription
    self.languageCodes = languageCodes
    self.customVocabulary = customVocabulary
    self.vadMode = vadMode
    self.vadSilenceMs = vadSilenceMs
    self.endpointAligned = endpointAligned
    super.init()
    let config = URLSessionConfiguration.default
    config.waitsForConnectivity = true
    config.timeoutIntervalForRequest = 10.0
    self.urlSession = URLSession(configuration: config, delegate: self, delegateQueue: nil)
  }

  func connect(
    onlyWhenIdle: Bool = false, expectedConnection: UInt64? = nil, reason: String = "reconnect"
  ) {
    guard !apiKey.isEmpty else { return }

    // A stale or deferred attempt is decided before any task exists, so it never allocates
    // one only to cancel it.
    lock.lock()
    let mayProceed = connectMayProceedLocked(
      onlyWhenIdle: onlyWhenIdle, expectedConnection: expectedConnection)
    lock.unlock()
    guard mayProceed else { return }
    guard GeminiEndpoint.isValidModelID(model) else {
      stopForInvalidModel()
      return
    }

    var request = URLRequest(url: GeminiEndpoint.bidiGenerateContentURL)
    request.timeoutInterval = 10.0
    request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")

    taskCreationLock.lock()
    lock.lock()
    let shutDown = isShutDown
    lock.unlock()
    guard !shutDown else {
      taskCreationLock.unlock()
      return
    }
    let task = urlSession.webSocketTask(with: request)
    taskCreationLock.unlock()
    lock.lock()
    // The task was built off the lock, and connect() runs on main, settleQueue, and the
    // URLSession delegate queue, so the same checks are repeated before any state changes.
    guard
      connectMayProceedLocked(onlyWhenIdle: onlyWhenIdle, expectedConnection: expectedConnection)
    else {
      lock.unlock()
      task.cancel(with: .goingAway, reason: nil)
      return
    }
    reconnectWorkItem?.cancel()
    reconnectWorkItem = nil
    sessionRotationWorkItem?.cancel()
    sessionRotationWorkItem = nil
    idleParkWorkItem?.cancel()
    idleParkWorkItem = nil
    let old = webSocketTask
    // A planned replacement right after a delivered turn: let the old socket finish reporting
    // that turn's usage while the new one connects.
    var retiredEpoch: UInt64?
    if reason == "turn_reset", readyState, let old, let token = completedTurnToken {
      retiredSessions[connectionID] = RetiredSession(
        task: old, turnToken: token, usageMeter: usageMeter)
      retiredEpoch = connectionID
    }
    completedTurnToken = nil
    sessionEstablishedAt = 0
    lastCloseIndicatedRejection = false
    lastCloseReasonCategory = nil
    lastCloseCode = nil
    setupErrorReceived = false
    // Only a caller-initiated connect clears the rejection streaks. Clearing them on the
    // reconnect path too would make the stops unreachable.
    if expectedConnection == nil {
      authRejectionCount = 0
      setupRejectionCount = 0
      vocabularyOmitted = false
    }
    reconnectEnabled = true
    if parked {
      parked = false
      wakingFromPark = true
    }
    connectionID &+= 1
    // Only a connect during an open turn counts. A heuristic finish closes its turn, then
    // retires the socket here before the engine reads the flag in settle().
    if turnOpen { turnConnectionChanged = true }
    let epoch = connectionID
    self.webSocketTask = task
    readyState = false
    connectedState = false
    if turnOpen && turnSentAnyMessage {
      turnHasAudioGap = true
      discardPendingWritesLocked()
    }
    rotateWhenIdle = false
    resetSessionContextLocked()
    pendingConnectReason = reason
    let turnOpenAtConnect = turnOpen
    lock.unlock()
    if let retiredEpoch {
      settleQueue.asyncAfter(deadline: .now() + Self.retiredUsageGraceSeconds) { [weak self] in
        self?.expireRetiredSession(epoch: retiredEpoch)
      }
    } else {
      old?.cancel(with: .goingAway, reason: nil)
    }

    // No per-attempt "connecting" line: the single "session ready" line logged once the
    // handshake completes (below) names this attempt's reason, so a planned rotation
    // costs one persisted line instead of two.
    Log.debug("WS", "Connecting to Gemini Live WebSockets (\(model), reason=\(reason))...")
    if let transport = connectTransport {
      transport(task, epoch)
    } else {
      task.resume()
      sendSetupMessage(task: task, epoch: epoch)
      listenForMessages(task: task, epoch: epoch)
    }
    onConnectionEvent?(Self.connectionEventKind(forConnectReason: reason), turnOpenAtConnect, nil)
  }

  /// The configured live model cannot name a Gemini model, so no socket is opened and turns use
  /// the backup route. Stops like a refused setup: reported once, and tried again only after an
  /// explicit connect() or a system wake.
  private func stopForInvalidModel() {
    lock.lock()
    reconnectEnabled = false
    parked = false
    lock.unlock()
    Log.error("WS", "The live model ID is not valid; not connecting. Check it in Settings.")
    onSetupRejected?()
  }

  /// Whether a connect attempt goes ahead. Caller holds `lock`. A scheduled attempt whose
  /// connection was already replaced, or that arrives after reconnects were stopped, is
  /// dropped. An idle-only attempt that finds a healthy open turn is deferred until that
  /// turn completes, which is the only state this changes. Nothing proceeds after shutdown().
  private func connectMayProceedLocked(onlyWhenIdle: Bool, expectedConnection: UInt64?) -> Bool {
    guard !isShutDown else { return false }
    if let expected = expectedConnection, expected != connectionID || !reconnectEnabled {
      return false
    }
    if onlyWhenIdle && turnOpen && readyState {
      rotateWhenIdle = true
      return false
    }
    return true
  }

  /// Opens a connection if the client is parked. Called at key-down, so the handshake runs
  /// alongside the microphone start, and again before a turn opens. A client that was
  /// disconnected, stopped after rejections, or shut down stays as it is.
  func wakeIfParked(reason: String = "wake") {
    lock.lock()
    let wake = parked && reconnectEnabled
    let epoch = connectionID
    lock.unlock()
    if wake { connect(expectedConnection: epoch, reason: reason) }
  }

  /// Ends a socket's usage grace window.
  func expireRetiredSession(epoch: UInt64) {
    lock.lock()
    let session = retiredSessions.removeValue(forKey: epoch)
    lock.unlock()
    session?.task.cancel(with: .goingAway, reason: nil)
  }

  /// A new or closed connection has no server-side transcript yet. Caller holds `lock`.
  private func resetSessionContextLocked() {
    sessionUsedBySmartTurn = false
    sessionCommittedTranscript = ""
    turnLastCumulativeServerFinal = nil
  }

  /// Maps the free-form `reason` a connect attempt is tagged with to one of the fixed
  /// connection_events kinds. Every reason this client actually passes to connect()
  /// ("startup", "rotation", "wake", "turn_reset", and the default "reconnect") is named
  /// explicitly; anything else still gets a kind rather than being dropped. "turn_reset"
  /// is the planned replacement of a session after a turn used it, kept apart from
  /// "reconnect" so those planned resets do not read as recoveries.
  private static func connectionEventKind(forConnectReason reason: String) -> String {
    switch reason {
    case "startup": return "connect_startup"
    case "rotation": return "connect_rotation"
    case "wake": return "connect_wake"
    case "turn_reset": return "connect_turn_reset"
    default: return "connect_reconnect"
    }
  }

  /// The session setup for the next handshake. Custom vocabulary is left out after the service
  /// refused a setup that carried it.
  func setupPayload() -> [String: Any] {
    lock.lock()
    let customVocabulary = vocabularyOmitted ? [] : self.customVocabulary
    lock.unlock()
    if ModelCapabilities.isDedicatedSTT(model) {
      // Dedicated STT Live Streaming Model. Documented setup shape (live-transcribe guide):
      // transcription options live in top-level setup.inputAudioTranscription - NOT inside
      // generationConfig - so mode/languages/vocabulary are actually honored by the server.
      var transcriptionConfig: [String: Any] = [
        "mode": smartTranscription ? "SMART" : "VERBATIM"
      ]
      if !languageCodes.isEmpty {
        transcriptionConfig["languageCodes"] = languageCodes
      }
      if !customVocabulary.isEmpty {
        transcriptionConfig["customVocabulary"] = customVocabulary
      }

      var setup: [String: Any] = [
        "model": "models/\(model)",
        "generationConfig": [
          "responseModalities": ["TEXT"]
        ],
        "inputAudioTranscription": transcriptionConfig,
      ]

      // Push-to-talk owns the ground truth of when speech starts and ends (the key hold),
      // so the default is manual activity signaling: server VAD otherwise declares
      // end-of-speech at natural pauses and stops transcribing mid-hold.
      switch vadMode {
      case "manual":
        setup["realtimeInputConfig"] = [
          "automaticActivityDetection": ["disabled": true]
        ]
      case "tuned":
        // Server VAD stays on but is made maximally pause-tolerant. These generic Live
        // API fields are not documented for the transcribe model specifically; a setup
        // rejection is surfaced by the server-error log line - fall back to VAD_MODE=auto.
        setup["realtimeInputConfig"] = [
          "automaticActivityDetection": [
            "disabled": false,
            "startOfSpeechSensitivity": "START_SENSITIVITY_HIGH",
            "endOfSpeechSensitivity": "END_SENSITIVITY_LOW",
            "silenceDurationMs": vadSilenceMs,
          ],
          "turnCoverage": "TURN_INCLUDES_ALL_INPUT",
        ]
      default:
        // "auto" and "hybrid": stock server-side VAD, no realtimeInputConfig sent. Hybrid
        // differs in how a turn ends, not in its setup.
        break
      }

      return ["setup": setup]
    } else {
      // Multimodal Conversational Audio Model with manual activity detection
      var instruction = """
        You are an ultra-fast, high-precision voice dictation engine.
        Transcribe the user's spoken words verbatim and polish into clean written prose.
        Rules:
        1. Output ONLY the exact transcribed words with proper grammar, punctuation, and capitalization.
        2. Remove speech disfluencies (um, uh, like, you know, stuttering, repeated words).
        3. Never converse, reply to questions, add commentary, or say things like "I understand", "Sure", or "Here is...".
        4. Never wrap text in quotation marks or code fences unless explicitly dictating code.
        5. If the audio is silent or unintelligible, output nothing.
        """
      if !languageCodes.isEmpty {
        instruction += "\nTarget language(s): \(languageCodes.joined(separator: ", "))"
      }
      if !customVocabulary.isEmpty {
        instruction +=
          "\n\nCustom vocabulary and technical terms to recognize accurately: \(customVocabulary.joined(separator: ", "))"
      }

      return [
        "setup": [
          "model": "models/\(model)",
          "generationConfig": [
            "responseModalities": ["AUDIO"],
            "thinkingConfig": [
              "thinkingLevel": "MINIMAL"
            ],
          ],
          "realtimeInputConfig": [
            "automaticActivityDetection": [
              "disabled": true
            ]
          ],
          "inputAudioTranscription": [:],
          "outputAudioTranscription": [:],
          "systemInstruction": [
            "parts": [
              [
                "text": instruction
              ]
            ]
          ],
        ]
      ]
    }

  }

  private func sendSetupMessage(task: URLSessionWebSocketTask, epoch: UInt64) {
    guard let jsonData = try? JSONSerialization.data(withJSONObject: setupPayload()),
      let jsonString = String(data: jsonData, encoding: .utf8)
    else {
      Log.error("WS", "Failed to serialize setup message.")
      return
    }

    task.send(.string(jsonString)) { [weak self] error in
      if let error = error { self?.connectionFailed(epoch: epoch, error: error) }
    }
  }

  /// Ends the current connection after a loss and decides what follows: an idle client parks, a
  /// refused key or setup is retried a bounded number of times and then stops, and an open turn
  /// reconnects with backoff. Every path retires the socket and its timers, and only the first
  /// report of an epoch's loss is acted on.
  ///
  /// `reason` only picks the connection_events kind this reports: the deliberate retirement of a
  /// SMART session that mixed earlier turns into its text ("context_mismatch") is kept apart
  /// from every other cause, so a planned retirement does not read as a lost connection.
  func connectionFailed(epoch: UInt64, error: Error, reason: String = "error") {
    lock.lock()
    // A parked or failed connection is already over, whichever callback reports it next.
    guard epoch == connectionID, epoch != failedConnectionID, !(parked && webSocketTask == nil)
    else {
      retiredSessions[epoch] = nil
      lock.unlock()
      return
    }
    failedConnectionID = epoch
    let turnOpenAtFailure = turnOpen
    let socketAgeS =
      sessionEstablishedAt > 0 ? ProcessInfo.processInfo.systemUptime - sessionEstablishedAt : nil
    let task = webSocketTask
    let status = (task?.response as? HTTPURLResponse)?.statusCode
    let closeCode = task?.closeCode.rawValue ?? 0
    // The receive error can beat the delegate's close callback; the task has the frame by then.
    if lastCloseReasonCategory == nil, let reason = task?.closeReason {
      recordCloseLocked(code: closeCode, reason: reason)
    }
    let closeCategory = lastCloseReasonCategory

    // An invalid key fails the upgrade with 400/401/403, or the server closes the socket and
    // names the key. A successful upgrade (101) proves the key and clears the streak; a
    // transport failure with no response leaves the streak alone.
    let authRejected = Self.isAuthRejection(status: status) || lastCloseIndicatedRejection
    if authRejected {
      authRejectionCount += 1
    } else if status != nil {
      authRejectionCount = 0
    }
    let stopForKey = authRejectionCount >= Self.maxAuthRejections
    let setupRejected =
      !authRejected && isSetupRejectionLocked(closeCode: lastCloseCode ?? closeCode)
    if setupRejected { setupRejectionCount += 1 }
    let stopForSetup = setupRejected && setupRejectionCount >= Self.maxSetupRejections
    let retrySetup = setupRejected && !stopForSetup
    let retryWithoutVocabulary = retrySetup && !customVocabulary.isEmpty && !vocabularyOmitted
    if retryWithoutVocabulary { vocabularyOmitted = true }
    if stopForKey || stopForSetup { reconnectEnabled = false }

    turnConnectionChanged = true
    readyState = false
    connectedState = false
    // Audio that only queued survives for the next handshake, unless there will be none, or
    // the turn is already waiting to finish: then the backup route is faster.
    let audioLost = turnSentAnyMessage || isCommitting || stopForKey || stopForSetup
    if turnOpen && (audioLost || (commitRequested && !retrySetup)) {
      turnHasAudioGap = true
      discardPendingWritesLocked()
    }
    let completion = hasFiredTurnCompletion ? nil : turnCompletion
    turnCompletion = nil
    if completion != nil {
      hasFiredTurnCompletion = true
      isCommitting = false
    }
    webSocketTask = nil
    cancelConnectionTimersLocked()
    if !retrySetup { wakingFromPark = false }
    let park =
      !turnOpen && !isCommitting && reconnectEnabled && !authRejected && !setupRejected
    if park { enterParkedLocked() }
    lock.unlock()

    task?.cancel(with: .goingAway, reason: nil)
    let kind = Self.lossEventKind(forFailureReason: reason)
    Log.info(
      "WS",
      Self.lossDescription(
        kind: kind, closeCode: closeCode, closeCategory: closeCategory, error: error,
        socketAgeS: socketAgeS))
    onConnectionEvent?(kind, turnOpenAtFailure, socketAgeS)
    completion?(.failure(error))
    if stopForKey {
      Log.error("WS", "API key rejected; not reconnecting.")
      onAuthRejected?()
    } else if stopForSetup {
      Log.error(
        "WS",
        "Live session setup rejected \(Self.maxSetupRejections) times; not reconnecting. Check the "
          + "live model, languages and vocabulary in Settings.")
      onSetupRejected?()
    } else if retrySetup {
      Log.warn(
        "WS",
        retryWithoutVocabulary
          ? "Live session setup rejected; retrying once without custom vocabulary."
          : "Live session setup rejected; retrying once.")
      connect(expectedConnection: epoch, reason: "reconnect")
    } else if park {
      Log.debug("WS", "Idle live session ended; parked until the next dictation.")
    } else {
      scheduleReconnect(epoch: epoch)
    }
  }

  /// Whether the service refused this connection's setup, as opposed to the connection being
  /// lost. Only a server verdict before setupComplete counts, and quota or timeout wording
  /// does not: those clear on their own. Caller holds `lock`.
  private func isSetupRejectionLocked(closeCode: Int) -> Bool {
    guard sessionEstablishedAt == 0, reconnectEnabled else { return false }
    if let category = lastCloseReasonCategory, category != "none", category != "other" {
      return false
    }
    return closeCode == URLSessionWebSocketTask.CloseCode.invalidFramePayloadData.rawValue
      || closeCode == URLSessionWebSocketTask.CloseCode.policyViolation.rawValue
      || setupErrorReceived
  }

  /// Leaves the client asleep with no socket and no timers. Caller holds `lock` and cancels
  /// the socket after releasing it.
  private func enterParkedLocked() {
    parked = true
    wakingFromPark = false
    webSocketTask = nil
    readyState = false
    connectedState = false
    sessionEstablishedAt = 0
    rotateWhenIdle = false
    reconnectAttempts = 0
    cancelConnectionTimersLocked()
    resetSessionContextLocked()
  }

  private func cancelConnectionTimersLocked() {
    reconnectWorkItem?.cancel()
    reconnectWorkItem = nil
    sessionRotationWorkItem?.cancel()
    sessionRotationWorkItem = nil
    idleParkWorkItem?.cancel()
    idleParkWorkItem = nil
  }

  /// Maps a connectionFailed `reason` to its connection_events kind.
  private static func lossEventKind(forFailureReason reason: String) -> String {
    switch reason {
    case "context_mismatch": return "lost_context_mismatch"
    default: return "lost_error"
    }
  }

  /// One diagnostics line per lost connection: the close code (0 when no close frame came),
  /// the close reason's category, and the error's domain and number. Never the reason or
  /// error text, which can quote request details.
  static func lossDescription(
    kind: String, closeCode: Int, closeCategory: String?, error: Error, socketAgeS: Double?
  ) -> String {
    let nsError = error as NSError
    let age = socketAgeS.map { String(format: "%.1fs", $0) } ?? "-"
    return "connection lost kind=\(kind) close=\(closeCode) "
      + "closeReason=\(closeCategory ?? "-") error=\(nsError.domain)/\(nsError.code) age=\(age)"
  }

  /// A fixed category for a close-frame reason, so the text itself is never logged.
  static func closeReasonCategory(_ reason: String) -> String {
    let lowered = reason.lowercased()
    if lowered.isEmpty { return "none" }
    if ["quota", "rate limit", "resource_exhausted", "resource exhausted"].contains(where: {
      lowered.contains($0)
    }) {
      return "quota"
    }
    if lowered == "internal"
      || ["unavailable", "overloaded", "internal error", "internal server"].contains(where: {
        lowered.contains($0)
      })
    {
      return "transient"
    }
    if mentionsKeyRejection(lowered) { return "key" }
    if lowered.contains("inactiv") { return "inactivity" }
    if ["deadline", "timeout", "timed out", "idle"].contains(where: { lowered.contains($0) }) {
      return "timeout"
    }
    return "other"
  }

  private static func isAuthRejection(status: Int?) -> Bool {
    guard let status else { return false }
    return status == 400 || status == 401 || status == 403
  }

  /// The server can also refuse the key after the upgrade succeeds, with a close frame.
  /// Record what it indicated; connectionFailed decides what to do about it. The code and
  /// the reason's category are logged; the reason text never is.
  func urlSession(
    _ session: URLSession, webSocketTask: URLSessionWebSocketTask,
    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?
  ) {
    lock.lock()
    let current = webSocketTask === self.webSocketTask
    if current { recordCloseLocked(code: closeCode.rawValue, reason: reason) }
    let category = lastCloseReasonCategory ?? "none"
    lock.unlock()
    if current { Log.info("WS", "close frame code=\(closeCode.rawValue) reason=\(category)") }
  }

  /// Close code 1008 alone is not a key verdict: services use it for quota, rate limits and
  /// inactivity too. Only a reason that names the key or authentication counts. Caller holds
  /// `lock`.
  private func recordCloseLocked(code: Int, reason: Data?) {
    let text = reason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
    lastCloseCode = code
    let category = Self.closeReasonCategory(text)
    lastCloseReasonCategory = category
    lastCloseIndicatedRejection = category == "key"
  }

  private static func mentionsKeyRejection(_ reason: String) -> Bool {
    let lowered = reason.lowercased()
    return lowered.contains("api key") || lowered.contains("api_key")
      || lowered.contains("unauthenticated")
  }

  private func listenForMessages(task: URLSessionWebSocketTask, epoch: UInt64) {
    task.receive { [weak self] result in
      guard let self = self else { return }
      switch result {
      case .success(let message):
        self.handleIncomingMessage(message, epoch: epoch)
        self.lock.lock()
        let listening =
          self.webSocketTask === task || self.retiredSessions[epoch] != nil
        self.lock.unlock()
        if listening { self.listenForMessages(task: task, epoch: epoch) }
      case .failure(let error): self.connectionFailed(epoch: epoch, error: error)
      }
    }
  }

  func handleIncomingMessage(_ message: URLSessionWebSocketTask.Message, epoch: UInt64) {
    var rawData: Data?
    switch message {
    case .string(let str):
      rawData = str.data(using: .utf8)
    case .data(let data):
      rawData = data
    @unknown default:
      break
    }

    guard let data = rawData,
      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else {
      return
    }

    // Actions to perform once the lock is released: logging, meter text, and callbacks
    // must never run while `lock` is held.
    var serverErrorMessage: String? = nil
    var didCompleteSetup = false
    var connectReasonForLog = ""
    var shouldParkForGoAway = false
    var liveTextUpdate: (label: String, elapsedMs: Double, fullText: String, textCopy: String)? =
      nil
    var shouldCompleteServerTurn = false
    // Set when a post-commit token arrives while committing: elapsed time since turnCommitTime,
    // used after unlock to (re)schedule the settle check. Finals get the short authoritative
    // grace; interims get the (mode-aware) quiet window.
    var quietRescheduleElapsedSinceCommit: Double? = nil
    var quietRescheduleIsFinal = false
    var messageTurn: UInt64 = 0
    // Set when a reused SMART session returned text this turn cannot be separated from.
    var sessionContextMismatch = false
    var usageTrace:
      (keys: String, prompt: Int?, response: Int?, afterTurnComplete: Bool, perTurn: Bool)? = nil
    var trailingUsage: (token: UUID, usage: LiveTokenUsage)? = nil

    lock.lock()

    // A message still in flight from a failed socket must not bring its session back.
    guard epoch == connectionID, epoch != failedConnectionID, !parked else {
      trailingUsage = recordRetiredUsageLocked(json, epoch: epoch)
      lock.unlock()
      if let trailing = trailingUsage { reportTrailingUsage(trailing) }
      return
    }

    messageTurn = turnID
    lastSocketActivityAt = ProcessInfo.processInfo.systemUptime

    // Round-trip split: the first server message of any kind after this turn's
    // commit, whatever it carries.
    if isCommitting, commitToFirstMsgMs == nil {
      commitToFirstMsgMs = (ProcessInfo.processInfo.systemUptime - turnCommitTime) * 1000.0
    }

    // 0. Server error handling
    if let errorObj = json["error"] as? [String: Any] {
      let message = (errorObj["message"] as? String) ?? "Unknown server error"
      serverErrorMessage = message
      let code = errorObj["code"] as? Int ?? 0
      let status = errorObj["status"] as? String ?? ""
      let transient =
        [408, 429].contains(code) || (500...599).contains(code)
        || ["UNAVAILABLE", "INTERNAL", "RESOURCE_EXHAUSTED", "DEADLINE_EXCEEDED"].contains(status)
      if transient {
        lastCloseReasonCategory = "transient"
      } else {
        let category = Self.closeReasonCategory(message)
        lastCloseReasonCategory = category
        if category == "key" { lastCloseIndicatedRejection = true }
        if sessionEstablishedAt == 0 {
          setupErrorReceived = true
        }
      }
    }

    // 0b. Usage metadata can accompany any server message; keep the latest counts.
    if let usage = json["usageMetadata"] as? [String: Any] {
      trailingUsage = recordUsageLocked(usage)
      // Field names and counts only, never transcript text. This line answers whether usage
      // arrives before or after turnComplete, which decides whether the settle-time read
      // can see it at all.
      usageTrace = (
        keys: usage.keys.sorted().joined(separator: ","),
        prompt: usage["promptTokenCount"] as? Int, response: LiveUsageMeter.outputCount(in: usage),
        afterTurnComplete: serverCompletionReceived || hasFiredTurnCompletion,
        perTurn: usageMeter.countsArePerTurn
      )
    }

    // 0c. Finalized text advances the server's SMART session context whether or not a turn
    // is open to consume it. Anything from an earlier connection was dropped by the epoch
    // guard above, so this only ever describes the current socket.
    if usesSmartSessionContext, let content = json["serverContent"] as? [String: Any],
      Self.transcription(in: content, key: "inputTranscription") != nil
        || Self.transcription(in: content, key: "inputAudioTranscription") != nil
    {
      sessionUsedBySmartTurn = true
    }

    // 1. Handshake confirmation
    if json["setupComplete"] != nil {
      self.connectedState = true
      self.readyState = true
      self.reconnectAttempts = 0
      didCompleteSetup = true
      connectReasonForLog = pendingConnectReason
      self.sessionEstablishedAt = ProcessInfo.processInfo.systemUptime
      scheduleSessionRotationLocked(epoch: epoch)
      scheduleIdleParkLocked(epoch: epoch, after: Self.idleParkSeconds)
      self.wakingFromPark = false
      // The handshake completed, so this key and this setup work.
      self.authRejectionCount = 0
      self.setupRejectionCount = 0
      self.lastCloseIndicatedRejection = false
      self.lastCloseReasonCategory = nil
      // Fresh session: server-side cumulative token counters restart from zero.
      self.usageMeter.startSession()
      // Fresh session: the server holds no transcript from earlier turns.
      resetSessionContextLocked()
    }
    // 2. Server goAway notification (Server scheduled disconnect)
    else if json["goAway"] != nil {
      rotateWhenIdle = true
      shouldParkForGoAway = !turnOpen && !isCommitting
    }
    // 3. Server content (transcription streaming)
    else if turnOpen, let serverContent = json["serverContent"] as? [String: Any] {
      var updatedText: String? = nil
      var isUserSpeech = false
      var isFinalTranscription = false

      // A whitespace-only payload counts as absent, so the next form in priority order is
      // read instead. Non-empty text reaches the accumulator exactly as sent: its joins
      // depend on the server's own spacing and line breaks.
      // PRIORITY 1: Finalized inputTranscription (e.g. gemini-transcribe-live-1) -
      // closes the current speech segment; earlier segments must be preserved.
      let primaryFinal = Self.transcription(in: serverContent, key: "inputTranscription")
      // PRIORITY 2: Progressive Interim Transcription - rewrites only the live segment.
      let interim =
        primaryFinal == nil
        ? Self.transcription(in: serverContent, key: "interimInputTranscription") : nil
      // PRIORITY 3: Alternative inputAudioTranscription (finalized form)
      let alternateFinal =
        primaryFinal == nil && interim == nil
        ? Self.transcription(in: serverContent, key: "inputAudioTranscription") : nil

      if Self.isAuthoritativeEmptyFinal(serverContent), usesSmartSessionContext, !turnHasAudioGap {
        // The spoken edit emptied the document. What was transcribed so far is the command
        // itself, so it must neither stay on screen nor be pasted.
        currentTurnText = ""
        committedTranscript = ""
        interimTranscript = ""
        turnLastCumulativeServerFinal = ""
        authoritativeEmptyFinal = true
        isUserSpeech = true
        if let text = interim {
          // Speech that continued past the edit, carried by the same message.
          applyInterimTranscription(text.raw)
          authoritativeEmptyFinal = false
        } else {
          isFinalTranscription = true
        }
        updatedText = mergedTranscript()
      } else if let finalText = primaryFinal ?? alternateFinal {
        authoritativeEmptyFinal = false
        let outcome = consumeFinalTranscriptionLocked(finalText)
        if outcome.applied {
          updatedText = mergedTranscript()
          isUserSpeech = true
          isFinalTranscription = true
        }
        if outcome.contextMismatch {
          // The same route a broken audio stream takes: the turn can no longer commit or
          // complete on this socket, and connectionFailed (below, off the lock) reports it.
          turnHasAudioGap = true
          discardPendingWritesLocked()
          sessionContextMismatch = true
        }
      } else if let text = interim {
        authoritativeEmptyFinal = false
        applyInterimTranscription(text.raw)
        updatedText = mergedTranscript()
        isUserSpeech = true
      }
      // PRIORITY 4: Multimodal text delta from modelTurn (raw append, no segmentation)
      else if let modelTurn = serverContent["modelTurn"] as? [String: Any],
        let parts = modelTurn["parts"] as? [[String: Any]]
      {
        var delta = ""
        for part in parts {
          if let text = part["text"] as? String {
            delta += text
          }
        }
        if !delta.isEmpty {
          authoritativeEmptyFinal = false
          committedTranscript += delta
          updatedText = mergedTranscript()
        }
      } else if let outputTranscription = serverContent["outputTranscription"] as? [String: Any],
        let text = outputTranscription["text"] as? String, !text.isEmpty
      {
        authoritativeEmptyFinal = false
        committedTranscript += text
        updatedText = mergedTranscript()
      }

      if let newText = updatedText {
        let now = ProcessInfo.processInfo.systemUptime
        self.lastTokenReceivedTime = now
        if usesHybridVad {
          if !isCommitting {
            holdFinalPosition = isFinalTranscription ? speechTracker.position : nil
          }
          // Anything that arrives after the commit decides the turn under the ordinary rules.
          holdFinalIsComplete = false
          if isFinalTranscription { speechAwaitsFinal = false }
        }
        if self.isCommitting {
          self.lastPostCommitTokenTime = now
          // Round-trip split: commit_to_final_ms is defined as the last
          // transcription message received before settle, so this is overwritten on every
          // post-commit update rather than latched on the first one.
          self.commitToFinalMs = (now - self.turnCommitTime) * 1000.0
          if isFinalTranscription {
            self.lastPostCommitFinalTime = now
          } else if isUserSpeech {
            // A speculative interim after a final means more content is still
            // streaming - the final we saw wasn't the last one.
            if usesHybridVad && (!committedTranscript.isEmpty || lastPostCommitFinalTime != nil) {
              speechAwaitsFinal = true
            }
            self.lastPostCommitFinalTime = nil
          }
          quietRescheduleElapsedSinceCommit = now - self.turnCommitTime
          quietRescheduleIsFinal = isFinalTranscription
        }
        if currentTurnText.isEmpty && firstTokenLatencyMs == 0 && turnCommitTime > 0
          && !newText.isEmpty
        {
          firstTokenLatencyMs = (now - turnCommitTime) * 1000.0
        }
        // Separate measurement: how long the service took to produce anything at all,
        // counted from the turn's activityStart rather than from the key release.
        if firstInterimLatencyMs == 0 && turnStartTime > 0 && !newText.isEmpty {
          firstInterimLatencyMs = (now - turnStartTime) * 1000.0
        }
        currentTurnText = newText
        let textCopy = currentTurnText
        let elapsedMs = turnCommitTime > 0 ? (now - turnCommitTime) * 1000.0 : 0
        let label = isUserSpeech ? "⚡ DICTATING" : "⚡ STREAMING"
        liveTextUpdate = (
          label: label, elapsedMs: elapsedMs, fullText: currentTurnText, textCopy: textCopy
        )
      }

      // Explicit turn completion / generation completion
      let isTurnComplete =
        (serverContent["turnComplete"] as? Bool) ?? (serverContent["turnComplete"] != nil)
      let isGenComplete =
        (serverContent["generationComplete"] as? Bool)
        ?? (serverContent["generationComplete"] != nil)

      // Under hybrid VAD a completion can belong to a segment that ended before the release,
      // even when it arrives after it. Only one that follows a post-commit final answers the
      // commit.
      let answersCommit = !usesHybridVad || lastPostCommitFinalTime != nil
      if isTurnComplete, !answersCommit { serverSegmentEnded = true }
      if (isTurnComplete || isGenComplete) && isCommitting && !turnHasAudioGap
        && !hasFiredTurnCompletion && answersCommit
      {
        serverCompletionReceived = true
        commitToTurnCompleteMs = (ProcessInfo.processInfo.systemUptime - turnCommitTime) * 1000.0
      }
      shouldCompleteServerTurn = serverCompletionReceived && commitWritesComplete

    }

    lock.unlock()

    // Logging & callbacks all run off the lock, in the same relative order as before.
    if let trace = usageTrace {
      Log.debug(
        "WS",
        "usageMetadata keys=[\(trace.keys)] prompt=\(trace.prompt.map(String.init) ?? "none") "
          + "response=\(trace.response.map(String.init) ?? "none") "
          + "afterTurnComplete=\(trace.afterTurnComplete) perTurnCounts=\(trace.perTurn)")
    }
    if let trailing = trailingUsage { reportTrailingUsage(trailing) }
    if serverErrorMessage != nil {
      connectionFailed(
        epoch: epoch,
        error: NSError(
          domain: "Tok", code: -3,
          userInfo: [NSLocalizedDescriptionKey: "Live API rejected the request."]))
    }
    if sessionContextMismatch {
      // The reason only, never the text. Failing the live turn hands it to the backup
      // route (a pending commit gets this error; a turn still recording stops being
      // committable), and connectionFailed retires the socket that carried the stale text.
      Log.warn(
        "WS",
        "Reused SMART session returned text that does not extend its earlier turns; "
          + "failing the live turn so the backup route transcribes it.")
      connectionFailed(
        epoch: epoch,
        error: NSError(
          domain: "Tok", code: -4,
          userInfo: [
            NSLocalizedDescriptionKey: "Live session mixed in text from an earlier turn."
          ]),
        reason: "context_mismatch")
    }
    if didCompleteSetup {
      pumpWrites()
      // One line per connection, covering both the attempt and its outcome, at the same
      // info level the old two-line (connecting + established) pair used, so a normal
      // (non-verbose) diagnostics log still shows every connect and which model it used.
      Log.info("WS", "Live session ready (\(connectReasonForLog), \(model))")
    }
    if shouldParkForGoAway {
      Log.info("WS", "Server asked for a new session while idle; parking.")
      closeConnection(parking: true, onlyWhenIdle: true, expectedConnection: epoch)
    }
    // Callbacks fire before any terminal write: stdout is unbuffered and a slow consumer
    // must never delay the HUD update or the turn's completion. The completion is invoked
    // directly - its only consumer immediately hops onto the app's sessionQueue, so the
    // old DispatchQueue.global() bounce added a scheduling hop for nothing.
    if let update = liveTextUpdate {
      onLiveTextUpdate?(update.textCopy)
      Log.meter(
        "[STREAM] \(update.fullText.count) characters received in \(String(format: "%.0f", update.elapsedMs)) ms"
      )
    }
    if shouldCompleteServerTurn { completeServerTurnIfReady(turn: messageTurn) }
    // A post-commit token arrived: (re)schedule the quiet-window settle check, never
    // earlier than minPostCommitWait after commit. Scheduling happens off-lock; the
    // pointer swap that replaces the previous pending item is its own short lock scope.
    if let elapsedSinceCommit = quietRescheduleElapsedSinceCommit {
      lock.lock()
      let expectedTurn = messageTurn
      let shouldSchedule = turnID == messageTurn && isCommitting && !hasFiredTurnCompletion
      lock.unlock()
      guard shouldSchedule else { return }
      let delay: Double
      if quietRescheduleIsFinal {
        delay = Self.settleFinalGrace + Self.settleTimerCushion
      } else {
        let quiet =
          expectsFinalAfterCommit ? Self.settleInterimQuietManual : Self.settleQuietWindow
        delay =
          max(quiet, Self.settleMinPostCommitWait - elapsedSinceCommit) + Self.settleTimerCushion
      }
      let item = DispatchWorkItem { [weak self] in self?.attemptSettle(turn: expectedTurn) }
      lock.lock()
      guard turnID == expectedTurn, isCommitting, !hasFiredTurnCompletion else {
        lock.unlock()
        return
      }
      settleWorkItem?.cancel()
      settleWorkItem = item
      lock.unlock()
      settleQueue.asyncAfter(deadline: .now() + delay, execute: item)
    }
  }

  private func reportTrailingUsage(_ trailing: (token: UUID, usage: LiveTokenUsage)) {
    Log.debug("WS", "usageMetadata arrived after its turn completed.")
    onTrailingUsageUpdate?(
      trailing.token, trailing.usage.inputTokens, trailing.usage.outputTokens)
  }

  // MARK: SMART session context

  /// True when a payload carries a finalized transcription whose text is missing or empty. An
  /// absent field says nothing, and whitespace is ignored as it always was.
  private static func isAuthoritativeEmptyFinal(_ serverContent: [String: Any]) -> Bool {
    guard let field = serverContent["inputTranscription"] as? [String: Any] else { return false }
    return ((field["text"] as? String) ?? "").isEmpty
  }

  /// One transcription field of a serverContent payload: the text as sent, and the same
  /// text trimmed. Nil when the field is absent or holds only whitespace.
  private static func transcription(in serverContent: [String: Any], key: String)
    -> (raw: String, trimmed: String)?
  {
    guard let field = serverContent[key] as? [String: Any], let raw = field["text"] as? String
    else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : (raw, trimmed)
  }

  /// Routes one finalized transcription into the open turn. Caller holds `lock`. The
  /// trimmed text decides session context; the accumulator gets the raw text, except on a
  /// reused SMART session, where it gets what remains once earlier turns are removed.
  /// `applied` is true when the turn's transcript took the text. `contextMismatch` is true
  /// when a reused SMART session returned text that does not extend what it had already
  /// committed, so this turn's words cannot be told apart from earlier ones and the caller
  /// must fail the live turn.
  private func consumeFinalTranscriptionLocked(_ finalText: (raw: String, trimmed: String)) -> (
    applied: Bool, contextMismatch: Bool
  ) {
    guard usesSmartSessionContext else {
      applyFinalTranscription(finalText.raw)
      return (true, false)
    }
    // No turn has completed on this connection, so the text is this turn's alone.
    guard !sessionCommittedTranscript.isEmpty else {
      turnLastCumulativeServerFinal = finalText.trimmed
      applySmartFinalTranscriptionLocked(finalText.raw)
      return (true, false)
    }
    // A turn that already failed on this socket takes no more finals, so one mismatch is
    // reported once however many finals follow it.
    guard !turnHasAudioGap else { return (false, false) }
    turnLastCumulativeServerFinal = finalText.trimmed
    guard
      let remainder = Self.strippingSessionPrefix(
        finalText.trimmed, committed: sessionCommittedTranscript)
    else { return (false, true) }
    guard !remainder.isEmpty else {
      // A replay of earlier turns with no new speech. Nothing of it belongs to this turn,
      // and it must not count as this turn's final when the settle rules run.
      currentTurnText = ""
      committedTranscript = ""
      interimTranscript = ""
      lastPostCommitFinalTime = nil
      holdFinalPosition = nil
      holdFinalIsComplete = false
      return (false, false)
    }
    applySmartFinalTranscriptionLocked(remainder)
    return (true, false)
  }

  /// A SMART final within one turn restates the turn so far, and may rewrite the
  /// punctuation where it joins new speech ("Hello world." then "Hello world, next
  /// sentence."). When the new final starts with everything already committed, under the
  /// session-prefix rules, it replaces the turn's text wholesale, which drops no words.
  /// Anything else keeps the ordinary segment rules, since a final that covers only its own
  /// segment would lose earlier speech if it replaced the turn's text. Caller holds `lock`.
  ///
  /// After the service completed a turn of its own during a hybrid hold, the next final is the
  /// whole updated document, so it replaces the text even where a spoken edit rewrote it.
  private func applySmartFinalTranscriptionLocked(_ text: String) {
    if serverSegmentEnded {
      serverSegmentEnded = false
      committedTranscript = text
      interimTranscript = ""
    } else if !committedTranscript.isEmpty,
      Self.strippingSessionPrefix(text, committed: committedTranscript) != nil
    {
      committedTranscript = text
      interimTranscript = ""
    } else {
      applyFinalTranscription(text)
    }
  }

  /// Punctuation that can end, or be rewritten at, the join between two turns' text.
  private static let sessionBoundaryPunctuation: Set<Character> = [
    ".", "!", "?", ",", ";", ":", "\u{2026}", "\u{0964}",
  ]

  /// Removes the text earlier turns already committed on this session from a cumulative
  /// finalized transcription. Returns what is new (empty when `incoming` only replays
  /// `committed`), or nil when `incoming` does not start with `committed`.
  ///
  /// Runs of whitespace compare as equal, and the punctuation that ended `committed` may
  /// have been rewritten or dropped once more speech followed it. The match has to end at
  /// a word boundary: the end of the text, or optional boundary punctuation followed by
  /// whitespace. A dot followed directly by more text is part of a word, so "Google" does
  /// not match "Google.com".
  static func strippingSessionPrefix(_ incoming: String, committed: String) -> String? {
    let text = Array(incoming.trimmingCharacters(in: .whitespacesAndNewlines))
    var prior = Array(committed.trimmingCharacters(in: .whitespacesAndNewlines))
    while let last = prior.last, last.isWhitespace || sessionBoundaryPunctuation.contains(last) {
      prior.removeLast()
    }
    guard !prior.isEmpty else { return nil }

    var priorIndex = 0
    var index = 0
    while priorIndex < prior.count {
      guard index < text.count else { return nil }
      if prior[priorIndex].isWhitespace {
        guard text[index].isWhitespace else { return nil }
        while priorIndex < prior.count, prior[priorIndex].isWhitespace { priorIndex += 1 }
        while index < text.count, text[index].isWhitespace { index += 1 }
      } else {
        guard prior[priorIndex] == text[index] else { return nil }
        priorIndex += 1
        index += 1
      }
    }

    // Whatever replaced the old terminator, then the boundary itself.
    while index < text.count, sessionBoundaryPunctuation.contains(text[index]) { index += 1 }
    guard index < text.count else { return "" }
    guard text[index].isWhitespace else { return nil }

    // Skip the separator, and any punctuation left standing alone where the old
    // terminator was. Punctuation attached to a word (".swift") belongs to the new text.
    while index < text.count {
      if text[index].isWhitespace {
        index += 1
        continue
      }
      var end = index
      while end < text.count, sessionBoundaryPunctuation.contains(text[end]) { end += 1 }
      guard end > index, end == text.count || text[end].isWhitespace else { break }
      index = end
    }
    return String(text[index...])
  }

  // MARK: Segment transcript accumulator (all three helpers assume `lock` is held)

  private func mergedTranscript() -> String {
    if committedTranscript.isEmpty { return interimTranscript }
    if interimTranscript.isEmpty { return committedTranscript }
    let needsSpace =
      !(committedTranscript.hasSuffix(" ") || committedTranscript.hasSuffix("\n")
      || interimTranscript.hasPrefix(" "))
    return committedTranscript + (needsSpace ? " " : "") + interimTranscript
  }

  private func applyInterimTranscription(_ text: String) {
    // Some server variants stream the interim as the full turn so far. If it already
    // contains everything committed, only the suffix is the live segment - otherwise the
    // interim IS the live segment and replaces only the previous interim.
    if !committedTranscript.isEmpty && text.hasPrefix(committedTranscript) {
      interimTranscript = String(text.dropFirst(committedTranscript.count))
    } else {
      interimTranscript = text
    }
  }

  private func applyFinalTranscription(_ text: String) {
    if committedTranscript.isEmpty {
      committedTranscript = text
    } else if text.hasPrefix(committedTranscript) {
      // Cumulative final covering the whole turn - replace wholesale.
      committedTranscript = text
    } else if committedTranscript.hasSuffix(text) {
      // Duplicate re-send of the segment just committed - nothing new.
    } else {
      // A corrected final can restate the tail of what is already committed while matching
      // neither a prefix nor a suffix, and appending it whole repeats those words. Drop the
      // overlap and append only what is actually new.
      let overlap = Self.transcriptOverlapLength(committed: committedTranscript, incoming: text)
      let addition = String(text.dropFirst(overlap))
      guard !addition.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        interimTranscript = ""
        return
      }
      let needsSpace =
        !(committedTranscript.hasSuffix(" ") || committedTranscript.hasSuffix("\n")
        || addition.hasPrefix(" "))
      committedTranscript += (needsSpace ? " " : "") + addition
    }
    interimTranscript = ""
  }

  /// Length, in characters, of the longest tail of `committed` that is also the head of
  /// `incoming`. Only whole-word overlaps count: trimming mid-word would splice two
  /// different words together, which is worse than leaving a repeat. The scan is capped so
  /// a long transcript cannot turn every final into quadratic work.
  static func transcriptOverlapLength(
    committed: String, incoming: String, limit: Int = 200
  ) -> Int {
    let tail = Array(committed.suffix(limit))
    let head = Array(incoming.prefix(limit))
    // Position 0 of the tail only starts a word when the tail is the whole committed text.
    let tailStartsAtWordBoundary = tail.count == committed.count
    var length = min(tail.count, head.count)
    while length > 0 {
      let start = tail.count - length
      if Array(tail.suffix(length)) == Array(head.prefix(length)),
        isWordStart(tail, index: start, includingZero: tailStartsAtWordBoundary),
        isWordEnd(head, index: length)
      {
        return length
      }
      length -= 1
    }
    return 0
  }

  /// True when `index` begins a word: a position right after whitespace, or the start of the
  /// scanned tail when that tail is the whole committed text.
  private static func isWordStart(
    _ characters: [Character], index: Int, includingZero: Bool
  ) -> Bool {
    index == 0 ? includingZero : characters[index - 1].isWhitespace
  }

  /// True when `index` ends a word: the end of the incoming head, a position followed by
  /// whitespace, or a position right after whitespace (the overlap ended with a space).
  private static func isWordEnd(_ characters: [Character], index: Int) -> Bool {
    if index == characters.count { return true }
    return characters[index].isWhitespace || characters[index - 1].isWhitespace
  }

  // Re-validates the settle rules against current authoritative state and, if any rule
  // holds, performs the once-only settle sequence. Safe to call redundantly from a stale
  // or overlapping timer: state (isCommitting/hasFiredTurnCompletion) is the source of
  // truth, not which timer fired.
  func attemptSettle(turn: UInt64) {
    lock.lock()
    guard turn == turnID, isCommitting, commitWritesComplete, !hasFiredTurnCompletion else {
      lock.unlock()
      return
    }

    if turnHasAudioGap {
      let epoch = connectionID
      lock.unlock()
      connectionFailed(
        epoch: epoch,
        error: NSError(
          domain: "Tok", code: -4,
          userInfo: [NSLocalizedDescriptionKey: "Live connection missed part of the recording."]))
      return
    }
    if serverCompletionReceived && hasResultLocked {
      lock.unlock()
      completeServerTurnIfReady(turn: turn)
      return
    }
    let now = ProcessInfo.processInfo.systemUptime
    let elapsedCommit = now - commitWritesCompletedAt
    let text = currentTurnText
    let hasResult = hasResultLocked
    let postCommitTokenTime = lastPostCommitTokenTime
    let postCommitFinalTime = lastPostCommitFinalTime

    var settleWithText = false
    var firedRule = ""
    if let finalTime = postCommitFinalTime {
      // An authoritative final transcription landed: settle after only a short grace
      // (long enough for a trailing segment's final to displace this timer), with no
      // minimum-wait floor - waiting longer adds latency, not accuracy.
      settleWithText = hasResult && (now - finalTime) >= Self.settleFinalGrace
      firedRule = "final_grace"
    } else if let postTime = postCommitTokenTime {
      // Only speculative interims so far. After an explicit end signal a final is expected,
      // so wait longer before pasting speculation; otherwise use the tight quiet window.
      let quietWindow =
        expectsFinalAfterCommit ? Self.settleInterimQuietManual : Self.settleQuietWindow
      let quietSincePostToken = now - postTime
      settleWithText =
        !speechAwaitsFinal && elapsedCommit >= Self.settleMinPostCommitWait && !text.isEmpty
        && quietSincePostToken >= quietWindow
      firedRule = "quiet_window"
    } else if holdFinalIsComplete {
      settleWithText = hasResult
      firedRule = "pre_release_final"
    } else if hasResult && !speechAwaitsFinal
      && elapsedCommit >= Self.settleInitialWaitWithoutTokens
    {
      settleWithText = true
      firedRule = "initial_wait"
    }

    let timedOut = !settleWithText && elapsedCommit >= Self.settleMaxWait
    guard settleWithText || timedOut else {
      lock.unlock()
      return
    }
    if timedOut, speechAwaitsFinal {
      // The words after the last final never came back. Failing hands the whole recording to
      // the backup route instead of pasting a transcript known to be short.
      let epoch = connectionID
      lock.unlock()
      connectionFailed(
        epoch: epoch,
        error: NSError(
          domain: "Tok", code: -4,
          userInfo: [NSLocalizedDescriptionKey: "Live transcription missed the end of the turn."]))
      return
    }

    completedUsage = usageMeter.turnUsage
    completedTurnToken = hasResult ? turnToken : nil
    completedFirstInterimMs = firstInterimLatencyMs > 0 ? firstInterimLatencyMs : nil
    hasFiredTurnCompletion = true
    isCommitting = false
    turnOpen = false
    discardPendingWritesLocked()
    settlePathValue = timedOut ? "timeout" : firedRule
    settleWorkItem?.cancel()
    settleWorkItem = nil
    settleMaxWorkItem?.cancel()
    settleMaxWorkItem = nil

    let totalLatencyMs = (now - turnCommitTime) * 1000.0
    if usesSmartSessionContext, hasResult, let cumulative = turnLastCumulativeServerFinal {
      sessionCommittedTranscript = cumulative
    }
    currentTurnText = ""
    committedTranscript = ""
    interimTranscript = ""
    let firstToken = firstTokenLatencyMs
    firstTokenLatencyMs = 0
    firstInterimLatencyMs = 0
    let cb = turnCompletion
    turnCompletion = nil
    let settledEpoch = connectionID
    lock.unlock()

    // A heuristic finish has no server boundary. Retire its socket before another turn
    // can accept delayed words from this one. Tagged as a planned reset, not a recovery.
    // The epoch makes connect() drop the reset if a disconnect() or the key-rejection stop
    // landed after the unlock, or another connect already replaced this socket.
    connect(expectedConnection: settledEpoch, reason: "turn_reset")

    // Completion before the terminal write, and directly on settleQueue - the consumer
    // re-dispatches onto sessionQueue itself, so the extra global-queue hop bought nothing.
    if hasResult {
      cb?(.success((text: text, firstTokenMs: firstToken, totalMs: totalLatencyMs)))
    } else {
      cb?(
        .failure(
          NSError(
            domain: "Tok", code: -2,
            userInfo: [NSLocalizedDescriptionKey: "No speech recognized before timeout."])))
    }
    Log.endMeter()
  }

  /// Whether the open turn has something to settle with: text, or the service's word that the
  /// dictated text is empty. Caller holds `lock`.
  private var hasResultLocked: Bool { !currentTurnText.isEmpty || authoritativeEmptyFinal }

  /// Opens a turn. `token` is the caller's identity for it, handed back with any usage that
  /// arrives after the turn completed.
  func startNewTurn(token: UUID = UUID()) {
    lock.lock()
    let abandoned = turnOpen
    lock.unlock()
    if abandoned { abandonTurn() }
    // Normally the key-down already woke a parked client. Waking before the turn opens keeps
    // this connect from counting as a connection change during the turn. It is tagged like the
    // reset below, because both put a fresh session under a starting turn.
    wakeIfParked(reason: "turn_reset")
    // A SMART session an earlier turn used (its audio reached the socket, or a final came
    // back) can restate that turn's text in this turn's transcript, even when the earlier
    // turn settled on interim text alone, so the turn starts on a new connection instead.
    // The turn is not open yet: nothing is flagged as an audio gap, and activityStart and
    // the audio queue until the handshake completes. Passing the epoch makes connect()
    // repeat this check under its own lock, so a disconnect() or the key-rejection stop
    // landing in between is never undone.
    lock.lock()
    let sessionEpoch = connectionID
    let resetSession = usesSmartSessionContext && sessionUsedBySmartTurn && reconnectEnabled
    lock.unlock()
    if resetSession { connect(expectedConnection: sessionEpoch, reason: "turn_reset") }
    lock.lock()
    let rotatedAtStart = resetSession && connectionID != sessionEpoch
    turnID &+= 1
    turnOpen = true
    discardPendingWritesLocked()
    turnHasAudioGap = false
    turnSentAnyMessage = false
    turnWrites = DispatchGroup()
    self.settleWorkItem?.cancel()
    self.settleWorkItem = nil
    self.settleMaxWorkItem?.cancel()
    self.settleMaxWorkItem = nil
    self.isCommitting = false
    commitWritesComplete = false
    serverCompletionReceived = false
    self.settlePathValue = nil
    self.currentTurnText = ""
    self.committedTranscript = ""
    self.interimTranscript = ""
    self.authoritativeEmptyFinal = false
    self.commitRequested = false
    self.turnToken = token
    self.completedTurnToken = nil
    self.firstTokenLatencyMs = 0
    self.firstInterimLatencyMs = 0
    self.completedFirstInterimMs = nil
    self.turnStartTime = ProcessInfo.processInfo.systemUptime
    self.hasFiredTurnCompletion = false
    self.turnCommitTime = 0
    self.lastTokenReceivedTime = 0
    self.lastPostCommitTokenTime = nil
    self.lastPostCommitFinalTime = nil
    self.turnCompletion = nil
    self.completedUsage = nil
    // connect() only flags a change while a turn is open, and this one opened just after.
    self.turnConnectionChanged = rotatedAtStart
    self.turnLastCumulativeServerFinal = nil
    self.speechTracker = LiveSpeechTracker()
    self.holdFinalPosition = nil
    self.serverSegmentEnded = false
    self.holdFinalIsComplete = false
    self.speechAwaitsFinal = false
    self.commitToLastSendMs = nil
    self.commitToFirstMsgMs = nil
    self.commitToFinalMs = nil
    self.commitToTurnCompleteMs = nil
    self.usageMeter.startTurn()
    lock.unlock()

    // Dispatch manual activityStart: the key press IS the start of speech whenever
    // server VAD is disabled (conversational models always; transcribe in manual mode)
    if usesManualActivity {
      sendTurnMessage(Self.activityStartFrame)
    }
  }

  private static let activityStartFrame = #"{"realtimeInput":{"activityStart":{}}}"#
  private static let activityEndFrame = #"{"realtimeInput":{"activityEnd":{}}}"#
  private static let audioStreamEndFrame = #"{"realtimeInput":{"audioStreamEnd":true}}"#
  private static let turnCompleteFrame = #"{"clientContent":{"turnComplete":true}}"#

  // Base64's alphabet (A-Za-z0-9+/=) needs no JSON escaping, so the fixed-shape
  // envelope is built once and the payload is spliced in directly, skipping
  // JSONSerialization on the hot per-chunk (CHUNK_MS, ~100ms) path. The Live API
  // documents raw 16-bit 16 kHz PCM as its only input format, so live audio stays
  // uncompressed (decision record: adhishthite/tok#17).
  private static let audioChunkJSONPrefix =
    "{\"realtimeInput\":{\"audio\":{\"mimeType\":\"audio/pcm;rate=16000\",\"data\":\""
  private static let audioChunkJSONSuffix = "\"}}}"

  // Reservations include the in-flight write. Invalidating a turn releases them once;
  // late transport callbacks cannot release reservations belonging to the next turn.
  private func discardPendingWritesLocked() {
    writeDeadline?.cancel()
    writeDeadline = nil
    for write in pendingWrites { write.writes.leave() }
    pendingWrites.removeAll(keepingCapacity: true)
    pendingWriteBytes = 0
    writeInFlight = false
  }

  private func armWriteDeadlineLocked() {
    writeDeadline?.cancel()
    guard let first = pendingWrites.first else {
      writeDeadline = nil
      return
    }
    let turn = turnID
    let id = first.id
    let item = DispatchWorkItem { [weak self] in
      guard let self = self else { return }
      self.lock.lock()
      guard self.turnID == turn, self.pendingWrites.first?.id == id else {
        self.lock.unlock()
        return
      }
      self.turnHasAudioGap = true
      self.discardPendingWritesLocked()
      let epoch = self.connectionID
      self.lock.unlock()
      self.connectionFailed(epoch: epoch, error: Self.writeBacklogError())
    }
    writeDeadline = item
    let remaining = max(
      0, first.admittedAt + Self.maxPendingWriteAge - ProcessInfo.processInfo.systemUptime)
    sendQueue.asyncAfter(deadline: .now() + remaining, execute: item)
  }

  private static func writeBacklogError() -> NSError {
    NSError(
      domain: "Tok", code: -4,
      userInfo: [NSLocalizedDescriptionKey: "Live audio delivery exceeded its queue budget."])
  }

  func sendTurnMessage(_ text: String) {
    lock.lock()
    guard turnOpen, !turnHasAudioGap else {
      lock.unlock()
      return
    }
    let admitted = admitWritesLocked([text])
    let epoch = connectionID
    lock.unlock()
    guard admitted else {
      connectionFailed(epoch: epoch, error: Self.writeBacklogError())
      return
    }
    pumpWrites()
  }

  /// Queues frames for the open turn, or marks the turn incomplete and drops its queue when
  /// they do not fit the budget. Caller holds `lock`, and after a false return reports the
  /// failure once it has released the lock.
  private func admitWritesLocked(_ frames: [String]) -> Bool {
    let now = ProcessInfo.processInfo.systemUptime
    for text in frames {
      if text.utf8.count > Self.maxPendingWriteBytes - pendingWriteBytes
        || pendingWrites.first.map({ now - $0.admittedAt >= Self.maxPendingWriteAge }) == true
      {
        turnHasAudioGap = true
        discardPendingWritesLocked()
        return false
      }
      nextWriteID &+= 1
      turnWrites.enter()
      pendingWrites.append(
        PendingWrite(id: nextWriteID, text: text, admittedAt: now, writes: turnWrites))
      pendingWriteBytes += text.utf8.count
      if pendingWrites.count == 1 { armWriteDeadlineLocked() }
    }
    return true
  }

  private func pumpWrites() {
    sendQueue.async { [weak self] in
      guard let self = self else { return }
      self.lock.lock()
      guard self.readyState, self.turnOpen, !self.turnHasAudioGap,
        !self.writeInFlight, let write = self.pendingWrites.first,
        let task = self.webSocketTask
      else {
        self.lock.unlock()
        return
      }
      self.writeInFlight = true
      self.turnSentAnyMessage = true
      // This turn's audio is about to reach the session, so in SMART mode the server may
      // keep its text whether or not a final ever arrives. The next turn starts on a new
      // connection unless this one has already been replaced.
      if self.usesSmartSessionContext { self.sessionUsedBySmartTurn = true }
      let epoch = self.connectionID
      let turn = self.turnID
      self.lock.unlock()
      self.writeTransport(task, write.text) { [weak self] error in
        guard let self = self else { return }
        self.lock.lock()
        guard self.turnID == turn, self.connectionID == epoch,
          self.pendingWrites.first?.id == write.id
        else {
          self.lock.unlock()
          return
        }
        if let error = error {
          self.turnHasAudioGap = true
          self.discardPendingWritesLocked()
          self.lock.unlock()
          self.connectionFailed(epoch: epoch, error: error)
          return
        }
        self.pendingWrites.removeFirst()
        self.pendingWriteBytes -= write.text.utf8.count
        self.writeInFlight = false
        self.lastSocketActivityAt = ProcessInfo.processInfo.systemUptime
        write.writes.leave()
        self.armWriteDeadlineLocked()
        self.lock.unlock()
        self.pumpWrites()
      }
    }
  }

  static func audioChunkFrame(_ pcmChunk: Data) -> String {
    audioChunkJSONPrefix + pcmChunk.base64EncodedString() + audioChunkJSONSuffix
  }

  func sendAudioChunk(_ pcmChunk: Data) {
    if usesHybridVad {
      let levels = LiveSpeechTracker.levels(pcm: pcmChunk)
      lock.lock()
      if turnOpen { speechTracker.append(levels) }
      lock.unlock()
    }
    sendTurnMessage(Self.audioChunkFrame(pcmChunk))
  }

  func commitTurn(
    completion:
      @escaping (Result<(text: String, firstTokenMs: Double, totalMs: Double), Error>) -> Void
  ) {
    lock.lock()
    commitRequested = turnOpen
    if turnOpen, !canCommitLocked {
      // The connection was lost since the caller checked. Release the queued audio now, so the
      // commit below fails at once instead of waiting for the write deadline.
      turnHasAudioGap = true
      discardPendingWritesLocked()
    }
    let writes = turnWrites
    let expectedTurn = turnID
    lock.unlock()
    writes.notify(queue: sendQueue) { [weak self] in
      self?.beginCommit(turn: expectedTurn, completion: completion)
    }
  }

  func beginCommit(
    turn expectedTurn: UInt64,
    completion:
      @escaping (Result<(text: String, firstTokenMs: Double, totalMs: Double), Error>) -> Void
  ) {
    let frames = terminalFrames
    // One critical section validates the turn, marks it committing, and queues its end signals
    // on the connection it validated. Releasing the lock in between would let an abandon and a
    // quick re-press put this turn's end signals into the next turn.
    lock.lock()
    guard expectedTurn == turnID, canCommitLocked else {
      lock.unlock()
      completion(
        .failure(
          NSError(
            domain: "Tok", code: -4,
            userInfo: [NSLocalizedDescriptionKey: "Live connection missed part of the recording."]))
      )
      return
    }
    let expectedEpoch = connectionID
    self.turnCommitTime = ProcessInfo.processInfo.systemUptime
    self.isCommitting = true
    commitWritesComplete = false
    serverCompletionReceived = false
    self.lastPostCommitTokenTime = nil
    self.lastPostCommitFinalTime = nil
    self.turnCompletion = completion
    self.hasFiredTurnCompletion = false
    if let position = holdFinalPosition {
      speechAwaitsFinal = speechTracker.hasSpeech(after: position)
      holdFinalIsComplete = !speechAwaitsFinal
    } else if usesHybridVad {
      // Interim text still open at the release is a partial hypothesis of words no final has
      // covered yet, so it must not settle the turn without an answer to the commit.
      speechAwaitsFinal = !interimTranscript.isEmpty
    }
    let admitted = admitWritesLocked(frames)
    let terminalWrites = turnWrites
    lock.unlock()
    guard admitted else {
      connectionFailed(epoch: expectedEpoch, error: Self.writeBacklogError())
      return
    }
    pumpWrites()
    terminalWrites.notify(queue: sendQueue) { [weak self] in
      self?.finishCommitWrites(turn: expectedTurn, epoch: expectedEpoch)
    }
  }

  /// End-of-turn signaling. Legacy (shipped) behavior sends all three of audioStreamEnd,
  /// activityEnd and clientContent.turnComplete. The dedicated transcribe docs show only ONE
  /// terminator per VAD mode (manual -> activityEnd; auto/tuned -> audioStreamEnd) and never
  /// clientContent.turnComplete - WS_ENDPOINT_ALIGNED opts into that shape. Conversational
  /// models are never aligned: clientContent.turnComplete is what triggers their generation.
  /// The order matters: audioStreamEnd flushes the encoder first, so all buffered audio lands
  /// inside the activity window that activityEnd closes.
  /// Hybrid VAD always ends with audioStreamEnd alone: activity markers belong to sessions with
  /// server detection turned off.
  private var terminalFrames: [String] {
    if usesHybridVad { return [Self.audioStreamEndFrame] }
    let aligned = endpointAligned && ModelCapabilities.isDedicatedSTT(model)
    var frames: [String] = []
    if !(aligned && usesManualActivity) { frames.append(Self.audioStreamEndFrame) }
    if usesManualActivity { frames.append(Self.activityEndFrame) }
    if !aligned { frames.append(Self.turnCompleteFrame) }
    return frames
  }

  private func finishCommitWrites(turn expectedTurn: UInt64, epoch expectedEpoch: UInt64) {
    lock.lock()
    guard turnID == expectedTurn, connectionID == expectedEpoch, isCommitting,
      !hasFiredTurnCompletion, !turnHasAudioGap, readyState
    else {
      lock.unlock()
      return
    }
    commitWritesComplete = true
    commitWritesCompletedAt = ProcessInfo.processInfo.systemUptime
    // Round-trip split: the last audio frame and end-of-turn signals are on the
    // wire once every write this commit queued has been acknowledged by its completion
    // handler (or, for the manual/aligned path with no separate terminal message, once the
    // audio itself has drained) - exactly the instant this notify fires.
    commitToLastSendMs = (commitWritesCompletedAt - turnCommitTime) * 1000.0
    var initialDelay = Self.settleInitialWaitWithoutTokens
    if let final = lastPostCommitFinalTime {
      initialDelay = max(0, Self.settleFinalGrace - (commitWritesCompletedAt - final))
    } else if let token = lastPostCommitTokenTime {
      let quiet = expectsFinalAfterCommit ? Self.settleInterimQuietManual : Self.settleQuietWindow
      initialDelay = max(Self.settleMinPostCommitWait, quiet - (commitWritesCompletedAt - token))
    }
    let initialItem = DispatchWorkItem { [weak self] in self?.attemptSettle(turn: expectedTurn) }
    let maxItem = DispatchWorkItem { [weak self] in self?.attemptSettle(turn: expectedTurn) }
    if ModelCapabilities.isDedicatedSTT(model) {
      settleWorkItem?.cancel()
      settleMaxWorkItem?.cancel()
      settleWorkItem = initialItem
      settleMaxWorkItem = maxItem
    }
    lock.unlock()
    // Preserve finals and server completion received before the send callbacks drained.
    completeServerTurnIfReady(turn: expectedTurn)
    if ModelCapabilities.isDedicatedSTT(model) {
      attemptSettle(turn: expectedTurn)
      settleQueue.asyncAfter(
        deadline: .now() + initialDelay + Self.settleTimerCushion, execute: initialItem)
      settleQueue.asyncAfter(
        deadline: .now() + Self.settleMaxWait + Self.settleTimerCushion, execute: maxItem)
    }
  }

  private func completeServerTurnIfReady(turn expectedTurn: UInt64) {
    lock.lock()
    guard turnID == expectedTurn, isCommitting, commitWritesComplete, serverCompletionReceived,
      !turnHasAudioGap, hasResultLocked, !hasFiredTurnCompletion
    else {
      lock.unlock()
      return
    }
    turnOpen = false
    completedUsage = usageMeter.turnUsage
    completedTurnToken = turnToken
    completedFirstInterimMs = firstInterimLatencyMs > 0 ? firstInterimLatencyMs : nil
    hasFiredTurnCompletion = true
    isCommitting = false
    settlePathValue = "server_turn_complete"
    settleWorkItem?.cancel()
    settleWorkItem = nil
    settleMaxWorkItem?.cancel()
    settleMaxWorkItem = nil
    let elapsed = (ProcessInfo.processInfo.systemUptime - turnCommitTime) * 1000
    let text = currentTurnText
    if usesSmartSessionContext, let cumulative = turnLastCumulativeServerFinal {
      sessionCommittedTranscript = cumulative
    }
    currentTurnText = ""
    committedTranscript = ""
    interimTranscript = ""
    let first = firstTokenLatencyMs
    firstTokenLatencyMs = 0
    firstInterimLatencyMs = 0
    let callback = turnCompletion
    turnCompletion = nil
    let rotate = rotateWhenIdle
    let resetSession = usesSmartSessionContext && reconnectEnabled
    let epoch = connectionID
    lock.unlock()
    callback?(.success((text: text, firstTokenMs: first, totalMs: elapsed)))
    if resetSession {
      // The session now holds this turn's text, and only a new connection clears it. The
      // swap runs after the completion, off the paste path, and gives way to a turn that
      // is already open: connect() then leaves rotateWhenIdle set for that turn's end.
      settleQueue.async { [weak self] in
        self?.connect(onlyWhenIdle: true, expectedConnection: epoch, reason: "turn_reset")
      }
    } else if rotate {
      scheduleReconnect(epoch: epoch, onlyWhenIdle: true, reason: "rotation")
    }
    Log.endMeter()
  }

  /// Whether the live route has transcribed anything this turn, including an edit that emptied
  /// the text again.
  var hasReceivedTokens: Bool {
    lock.lock()
    defer { lock.unlock() }
    return hasResultLocked || firstTokenLatencyMs > 0
  }

  /// Sessions are capped at ten minutes by the service. Giving one up at eight minutes means a
  /// turn never starts with only seconds left. An idle session parks; a turn in progress
  /// defers the swap until it completes. Caller holds `lock`.
  private func scheduleSessionRotationLocked(epoch: UInt64) {
    sessionRotationWorkItem?.cancel()
    let item = DispatchWorkItem { [weak self] in self?.rotateAgedSession(epoch: epoch) }
    sessionRotationWorkItem = item
    settleQueue.asyncAfter(deadline: .now() + Self.sessionRotationSeconds, execute: item)
  }

  func rotateAgedSession(epoch: UInt64) {
    lock.lock()
    guard epoch == connectionID else {
      lock.unlock()
      return
    }
    sessionRotationWorkItem = nil
    let idle = !turnOpen && !isCommitting
    if !idle { rotateWhenIdle = true }
    lock.unlock()
    if idle { closeConnection(parking: true, onlyWhenIdle: true, expectedConnection: epoch) }
  }

  /// Arms the check that parks a session the service should already have closed. Caller holds
  /// `lock`.
  private func scheduleIdleParkLocked(epoch: UInt64, after delay: TimeInterval) {
    idleParkWorkItem?.cancel()
    let item = DispatchWorkItem { [weak self] in self?.parkIfIdleTooLong(epoch: epoch) }
    idleParkWorkItem = item
    settleQueue.asyncAfter(deadline: .now() + delay, execute: item)
  }

  func parkIfIdleTooLong(epoch: UInt64) {
    lock.lock()
    guard epoch == connectionID, readyState else {
      lock.unlock()
      return
    }
    let quiet = ProcessInfo.processInfo.systemUptime - lastSocketActivityAt
    let busy = turnOpen || isCommitting
    if busy || quiet < Self.idleParkSeconds {
      scheduleIdleParkLocked(
        epoch: epoch, after: busy ? Self.idleParkSeconds : Self.idleParkSeconds - quiet)
      lock.unlock()
      return
    }
    lock.unlock()
    closeConnection(parking: true, onlyWhenIdle: true, expectedConnection: epoch)
  }

  private func scheduleReconnect(
    epoch: UInt64, onlyWhenIdle: Bool = false, reason: String = "reconnect"
  ) {
    lock.lock()
    guard epoch == connectionID, reconnectEnabled, reconnectWorkItem == nil else {
      lock.unlock()
      return
    }
    reconnectAttempts += 1
    let delay = min(10.0, pow(2.0, Double(min(reconnectAttempts, 4))))
    let item = DispatchWorkItem { [weak self] in
      guard let self = self else { return }
      self.lock.lock()
      let current = self.connectionID == epoch && self.reconnectEnabled
      self.reconnectWorkItem = nil
      self.lock.unlock()
      if current {
        self.connect(onlyWhenIdle: onlyWhenIdle, expectedConnection: epoch, reason: reason)
      }
    }
    reconnectWorkItem = item
    lock.unlock()
    settleQueue.asyncAfter(deadline: .now() + delay, execute: item)
  }

  func abandonTurn() {
    lock.lock()
    // Replace the socket only when this turn could have left it unusable: something of the
    // turn reached it, a SMART turn already used the session, a goAway asked for a swap, or
    // the socket failed and is waiting out a reconnect backoff. A turn that only queued
    // writes behind a clean handshake (the usual case right after a session reset) leaves
    // that handshake alone instead of cancelling it and starting over.
    let needsRotation =
      turnOpen
      && (turnSentAnyMessage || sessionUsedBySmartTurn || rotateWhenIdle
        || reconnectWorkItem != nil)
    turnOpen = false
    discardPendingWritesLocked()
    turnCompletion = nil
    isCommitting = false
    hasFiredTurnCompletion = true
    commitRequested = false
    // Another route settled this turn, or nobody wants it: its Live usage has no owner.
    completedTurnToken = nil
    let ownerless = retiredSessions.filter { $0.value.turnToken == turnToken }
    for epoch in ownerless.keys { retiredSessions[epoch] = nil }
    settleWorkItem?.cancel()
    settleMaxWorkItem?.cancel()
    let epoch = connectionID
    lock.unlock()
    for session in ownerless.values { session.task.cancel(with: .goingAway, reason: nil) }
    // A planned reset, bound to this epoch: it never restarts a client that disconnect() or
    // the key-rejection stop turned off, and leaves the rejection streak alone.
    if needsRotation { connect(expectedConnection: epoch, reason: "turn_reset") }
  }

  /// Closes the connection and stays closed until an explicit connect().
  func disconnect() { closeConnection(parking: false) }

  /// Puts an idle client to sleep, for example when the screen locks. A turn in progress, and a
  /// client that is closed or stopped, are left alone.
  func park() { closeConnection(parking: true, onlyWhenIdle: true) }

  /// The Mac slept. A socket often survives that half-dead, accepting sends and never
  /// answering, so it is dropped even with a turn open, and the next key-down connects again.
  /// A wake also gives a client that stopped after rejections a fresh start.
  func parkAfterSystemWake() { closeConnection(parking: true, clearingStops: true) }

  private func closeConnection(
    parking: Bool, onlyWhenIdle: Bool = false, clearingStops: Bool = false,
    expectedConnection: UInt64? = nil
  ) {
    lock.lock()
    // A client waiting out a reconnect backoff has no socket, but it still has to go to sleep.
    let closed = !reconnectEnabled || (webSocketTask == nil && reconnectWorkItem == nil)
    let busyOrClosed = turnOpen || isCommitting || closed
    guard !(parking && isShutDown), !(onlyWhenIdle && busyOrClosed),
      expectedConnection == nil || expectedConnection == connectionID
    else {
      lock.unlock()
      return
    }
    connectionID &+= 1
    let hadConnection = webSocketTask != nil
    let socketAgeS =
      sessionEstablishedAt > 0 ? ProcessInfo.processInfo.systemUptime - sessionEstablishedAt : nil
    let turnOpenAtDisconnect = turnOpen
    if turnOpen || !parking { turnConnectionChanged = true }
    if clearingStops {
      reconnectEnabled = true
      authRejectionCount = 0
      setupRejectionCount = 0
      vocabularyOmitted = false
    }
    settleWorkItem?.cancel()
    settleWorkItem = nil
    settleMaxWorkItem?.cancel()
    settleMaxWorkItem = nil
    let task = webSocketTask
    enterParkedLocked()
    var closing = [task].compactMap { $0 }
    if !parking {
      parked = false
      reconnectEnabled = false
      closing += retiredSessions.values.map(\.task)
      retiredSessions.removeAll()
    }
    if turnOpen { turnHasAudioGap = true }
    discardPendingWritesLocked()
    let completion = turnCompletion
    turnCompletion = nil
    isCommitting = false
    lock.unlock()
    for task in closing { task.cancel(with: .normalClosure, reason: nil) }
    if hadConnection { onConnectionEvent?("closed_by_client", turnOpenAtDisconnect, socketAgeS) }
    completion?(
      .failure(
        NSError(
          domain: "Tok", code: -4,
          userInfo: [NSLocalizedDescriptionKey: "Live connection closed."])))
  }

  /// Called between turns when settings replace the client. Invalidate every live callback
  /// immediately. Only completed turns may continue reporting usage until shutdown.
  func retireForUsage() -> Bool {
    lock.lock()
    isShutDown = true
    reconnectEnabled = false
    cancelConnectionTimersLocked()
    var unused = webSocketTask
    if let task = webSocketTask, let token = completedTurnToken, readyState {
      retiredSessions[connectionID] = RetiredSession(
        task: task, turnToken: token, usageMeter: usageMeter)
      unused = nil
    }
    connectionID &+= 1
    webSocketTask = nil
    readyState = false
    connectedState = false
    parked = false
    let waiting = !retiredSessions.isEmpty
    lock.unlock()
    unused?.cancel(with: .goingAway, reason: nil)
    return waiting
  }

  /// Ends the client for good. Every later connect or wake is ignored.
  func shutdown() {
    lock.lock()
    isShutDown = true
    lock.unlock()
    disconnect()
    taskCreationLock.lock()
    urlSession.invalidateAndCancel()
    taskCreationLock.unlock()
  }

}
