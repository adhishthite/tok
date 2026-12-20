// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation
import XCTest

@testable import TokEngine

/// SMART transcription keeps text context across the turns of one live session, so a
/// session is replaced once a turn has used it: in the background after the server
/// completes a turn, and at the start of a turn that would otherwise inherit earlier text.
/// When a session is reused anyway, the earlier turns' text is removed from each finalized
/// transcription, and a transcript that cannot be separated fails the live turn.
final class LiveSessionResetTests: XCTestCase {
  private static let conversationalModel = "gemini-live-conversational-fixture"

  /// A client whose connects stay off the network, and the connection_events kinds it
  /// reports. Events arrive on the test thread and on settleQueue, so reads take the lock.
  private func offlineClient(
    model: String = "gemini-3.5-transcribe-live", smart: Bool = true
  ) -> (client: GeminiLiveClient, kinds: () -> [String]) {
    let client = GeminiLiveClient(
      apiKey: "fixture-key", model: model, smartTranscription: smart)
    client.connectTransport = { _, _ in }
    let eventLock = NSLock()
    var recorded: [String] = []
    client.onConnectionEvent = { kind, _, _ in
      eventLock.lock()
      recorded.append(kind)
      eventLock.unlock()
    }
    return (
      client,
      {
        eventLock.lock()
        defer { eventLock.unlock() }
        return recorded
      }
    )
  }

  /// Runs one turn to a server completion and returns what it delivered.
  @discardableResult
  private func completeTurn(_ client: GeminiLiveClient, final text: String) -> String? {
    var delivered: String?
    client.fixtureOpen()
    client.fixtureCompletion { result in
      if case .success(let value) = result { delivered = value.text }
    }
    client.fixtureMessage(["inputTranscription": ["text": text], "turnComplete": true])
    return delivered
  }

  /// Parks settleQueue until the returned closure runs, so a queued session reset can be
  /// observed before it executes. The wait is bounded either way.
  private func holdSettleQueue(_ client: GeminiLiveClient) -> () -> Void {
    let gate = DispatchSemaphore(value: 0)
    client.settleQueue.async { _ = gate.wait(timeout: .now() + 5) }
    return { gate.signal() }
  }

  /// Three consecutive connections refused for their key, which stops the reconnect loop.
  private func stopForRejectedKey(_ client: GeminiLiveClient) {
    client.connect(reason: "startup")
    for attempt in 1...3 {
      if attempt > 1 { client.connect(expectedConnection: connectionID(client)) }
      client.fixtureServerClose(code: .policyViolation, reason: "API key not valid")
    }
  }

  private func connectionID(_ client: GeminiLiveClient) -> UInt64 {
    client.lock.lock()
    defer { client.lock.unlock() }
    return client.connectionID
  }

  private func deferredRotation(_ client: GeminiLiveClient) -> Bool {
    client.lock.lock()
    defer { client.lock.unlock() }
    return client.rotateWhenIdle
  }

  private func sessionUsed(_ client: GeminiLiveClient) -> Bool {
    client.lock.lock()
    defer { client.lock.unlock() }
    return client.sessionUsedBySmartTurn
  }

  private func committedSessionText(_ client: GeminiLiveClient) -> String {
    client.lock.lock()
    defer { client.lock.unlock() }
    return client.sessionCommittedTranscript
  }

  private func markSessionUsed(_ client: GeminiLiveClient) {
    client.lock.lock()
    client.sessionUsedBySmartTurn = true
    client.lock.unlock()
  }

  // MARK: Background reset after a server turn completion

  func testServerTurnCompletionResetsASmartSessionInTheBackground() {
    let (client, kinds) = offlineClient()
    let before = connectionID(client)
    let release = holdSettleQueue(client)
    let delivered = completeTurn(client, final: "First turn.")
    XCTAssertEqual(delivered, "First turn.")
    XCTAssertEqual(
      connectionID(client), before, "the completion is delivered before the session is replaced")
    XCTAssertEqual(committedSessionText(client), "First turn.")
    release()
    client.settleQueue.sync {}
    XCTAssertEqual(kinds(), ["connect_turn_reset"])
    XCTAssertEqual(connectionID(client), before &+ 1)
    XCTAssertEqual(client.socketStateAtKeydown.state, "connecting")
    XCTAssertFalse(sessionUsed(client), "the new connection starts without context")
    XCTAssertEqual(committedSessionText(client), "")
    client.shutdown()
  }

  func testVerbatimSessionIsReusedAfterAServerTurnCompletion() {
    let (client, kinds) = offlineClient(smart: false)
    let before = connectionID(client)
    XCTAssertEqual(completeTurn(client, final: "First turn."), "First turn.")
    client.settleQueue.sync {}
    XCTAssertEqual(kinds(), [])
    XCTAssertEqual(connectionID(client), before)
    XCTAssertFalse(sessionUsed(client))
    client.shutdown()
  }

  func testConversationalSessionIsReusedAfterAServerTurnCompletion() {
    let (client, kinds) = offlineClient(model: Self.conversationalModel)
    let before = connectionID(client)
    XCTAssertEqual(completeTurn(client, final: "First turn."), "First turn.")
    client.settleQueue.sync {}
    XCTAssertEqual(kinds(), [])
    XCTAssertEqual(connectionID(client), before)
    client.shutdown()
  }

  func testDisconnectCancelsAQueuedSessionReset() {
    let (client, kinds) = offlineClient()
    let release = holdSettleQueue(client)
    completeTurn(client, final: "First turn.")
    client.disconnect()
    let afterDisconnect = connectionID(client)
    release()
    client.settleQueue.sync {}
    XCTAssertEqual(kinds(), [], "a reset queued before disconnect never reconnects")
    XCTAssertEqual(connectionID(client), afterDisconnect)
    XCTAssertEqual(client.socketStateAtKeydown.state, "closed")
    client.shutdown()
  }

  func testQueuedSessionResetDefersToATurnThatIsAlreadyOpen() {
    let (client, kinds) = offlineClient()
    let before = connectionID(client)
    let release = holdSettleQueue(client)
    completeTurn(client, final: "First turn.")
    // The next turn opens, ready, before the queued reset runs. startNewTurn() would replace
    // the used session itself, so this drives the connect guard directly.
    client.fixtureOpen()
    release()
    client.settleQueue.sync {}
    XCTAssertEqual(kinds(), [], "a healthy open turn is not interrupted")
    XCTAssertEqual(connectionID(client), before)
    XCTAssertTrue(deferredRotation(client), "the reset is owed once the open turn ends")
    XCTAssertTrue(client.canCommitTurn)

    var second: String?
    client.fixtureCompletion { result in
      if case .success(let value) = result { second = value.text }
    }
    client.fixtureMessage([
      "inputTranscription": ["text": "First turn. Second turn."], "turnComplete": true,
    ])
    XCTAssertEqual(second, "Second turn.")
    client.settleQueue.sync {}
    XCTAssertEqual(kinds(), ["connect_turn_reset"])
    XCTAssertEqual(connectionID(client), before &+ 1)
    XCTAssertFalse(deferredRotation(client))
    client.shutdown()
  }

  // MARK: Proactive reset at turn start

  func testFinalizedTextMarksSessionContextEvenWithNoTurnOpen() {
    let (client, _) = offlineClient()
    client.fixtureSetupComplete()
    XCTAssertFalse(sessionUsed(client))
    client.fixtureMessage(["inputTranscription": ["text": " \n "]])
    XCTAssertFalse(sessionUsed(client), "whitespace is not context")
    client.fixtureMessage(["interimInputTranscription": ["text": "speculative words"]])
    XCTAssertFalse(sessionUsed(client), "an interim is not finalized text")
    client.fixtureMessage(["inputTranscription": ["text": "Stale words."]], oldConnection: true)
    XCTAssertFalse(sessionUsed(client), "an earlier connection says nothing about this one")
    client.fixtureMessage(["inputAudioTranscription": ["text": "Late words."]])
    XCTAssertTrue(sessionUsed(client))
    XCTAssertEqual(client.fixtureText(), "", "a closed turn still ignores the text itself")
    client.fixtureSetupComplete()
    XCTAssertFalse(sessionUsed(client), "a new session starts clean")
    client.shutdown()
  }

  func testVerbatimSessionNeverRecordsContext() {
    let (client, kinds) = offlineClient(smart: false)
    client.fixtureSetupComplete()
    client.fixtureMessage(["inputTranscription": ["text": "Late words."]])
    XCTAssertFalse(sessionUsed(client))
    client.startNewTurn()
    XCTAssertEqual(kinds(), [])
    XCTAssertFalse(client.lastConnectionChangedDuringTurn)
    client.shutdown()
  }

  func testTurnStartReplacesASessionThatAlreadyHasContext() {
    let (client, kinds) = offlineClient()
    client.fixtureSetupComplete()
    client.fixtureMessage(["inputTranscription": ["text": "Words from an earlier turn."]])
    let before = connectionID(client)
    client.startNewTurn()
    XCTAssertEqual(kinds(), ["connect_turn_reset"])
    XCTAssertEqual(connectionID(client), before &+ 1)
    XCTAssertTrue(
      client.lastConnectionChangedDuringTurn, "the reset is recorded against the new turn")
    XCTAssertFalse(sessionUsed(client))
    XCTAssertEqual(client.socketStateAtKeydown.state, "connecting")
    XCTAssertFalse(client.recoveryGap, "a reset before the turn opens loses no audio")
    client.recoveryDrain()
    XCTAssertEqual(client.recoveryPending, 1, "activityStart waits for the new handshake")

    // Starting again abandons the open turn. Its activityStart only queued behind the clean
    // handshake, so that handshake is kept, and the new session has no context, so the
    // turn start adds no second reset either.
    client.startNewTurn()
    XCTAssertEqual(kinds(), ["connect_turn_reset"])
    XCTAssertEqual(connectionID(client), before &+ 1)
    XCTAssertFalse(client.lastConnectionChangedDuringTurn)
    client.shutdown()
  }

  func testTurnStartResetSupersedesAQueuedBackgroundReset() {
    let (client, kinds) = offlineClient()
    let before = connectionID(client)
    let release = holdSettleQueue(client)
    completeTurn(client, final: "First turn.")
    XCTAssertTrue(sessionUsed(client))
    client.startNewTurn()
    XCTAssertEqual(kinds(), ["connect_turn_reset"])
    XCTAssertEqual(connectionID(client), before &+ 1)
    release()
    client.settleQueue.sync {}
    XCTAssertEqual(kinds(), ["connect_turn_reset"], "the queued reset is stale and dropped")
    XCTAssertEqual(connectionID(client), before &+ 1)
    XCTAssertFalse(client.recoveryGap)
    XCTAssertFalse(deferredRotation(client))
    client.shutdown()
  }

  func testTurnStartDoesNotReconnectADisconnectedClient() {
    let (client, kinds) = offlineClient()
    client.fixtureSetupComplete()
    client.disconnect()
    markSessionUsed(client)
    let before = connectionID(client)
    client.startNewTurn()
    XCTAssertEqual(kinds(), [], "disconnect stays in force")
    XCTAssertEqual(connectionID(client), before)
    XCTAssertFalse(client.lastConnectionChangedDuringTurn)
    XCTAssertEqual(client.socketStateAtKeydown.state, "closed")
    client.shutdown()
  }

  func testTurnStartDoesNotReconnectAfterTheKeyRejectionStop() {
    let (client, kinds) = offlineClient()
    var rejections = 0
    client.onAuthRejected = { rejections += 1 }
    stopForRejectedKey(client)
    let epoch = connectionID(client)
    let eventsAtStop = kinds()
    XCTAssertEqual(rejections, 1)
    // Each turn after the stop opens and is abandoned, as a REST-settled turn is. Neither
    // the turn start nor the abandon may restart the client or clear the rejection streak.
    for turn in 1...3 {
      markSessionUsed(client)
      client.startNewTurn()
      XCTAssertFalse(client.lastConnectionChangedDuringTurn, "turn \(turn)")
      client.abandonTurn()
      XCTAssertEqual(connectionID(client), epoch, "turn \(turn): the stop stays in force")
    }
    // A late callback of the dead socket neither reports the key again nor reconnects.
    client.connectionFailed(epoch: epoch, error: NSError(domain: "fixture", code: 1))
    XCTAssertEqual(rejections, 1)
    client.settleQueue.sync {}
    XCTAssertEqual(kinds(), eventsAtStop, "nothing follows the stop")
    XCTAssertEqual(connectionID(client), epoch)
    client.shutdown()
  }

  func testAHeuristicSettleDoesNotReconnectAfterTheKeyRejectionStop() {
    let (client, kinds) = offlineClient()
    stopForRejectedKey(client)
    let epoch = connectionID(client)
    let eventsAtStop = kinds()
    client.startNewTurn()
    var delivered: String?
    client.fixtureCompletion { result in
      if case .success(let value) = result { delivered = value.text }
    }
    // The text a turn already had when the stop landed. The dead socket itself sends no more.
    client.lock.lock()
    client.currentTurnText = "late words"
    client.lock.unlock()
    // The settle ceiling has passed: the turn settles on its interim text, and the reset
    // that follows a heuristic finish is dropped because reconnects are stopped.
    client.recoveryForceSettleAge()
    XCTAssertEqual(delivered, "late words")
    client.settleQueue.sync {}
    XCTAssertEqual(kinds(), eventsAtStop, "no connect after the stop")
    XCTAssertEqual(connectionID(client), epoch)
    client.shutdown()
  }

  func testAbandonTurnDoesNotReconnectADisconnectedClient() {
    let (client, kinds) = offlineClient()
    client.fixtureSetupComplete()
    client.startNewTurn()
    client.disconnect()
    let afterDisconnect = connectionID(client)
    for _ in 1...2 {
      client.abandonTurn()
      client.startNewTurn()
    }
    client.abandonTurn()
    XCTAssertFalse(
      kinds().contains { $0.hasPrefix("connect_") }, "disconnect stays in force: \(kinds())")
    XCTAssertEqual(connectionID(client), afterDisconnect)
    XCTAssertEqual(client.socketStateAtKeydown.state, "closed")
    client.shutdown()
  }

  func testAbandonTurnReplacesTheSocketAsAPlannedReset() {
    let (client, kinds, probe) = readyClient(smart: false)
    let before = connectionID(client)
    client.startNewTurn()
    client.recoveryDrain()
    XCTAssertEqual(probe.sent.count, 1, "activityStart reached the socket")
    XCTAssertEqual(kinds(), [], "a VERBATIM session is reused at turn start")
    client.abandonTurn()
    XCTAssertEqual(kinds(), ["connect_turn_reset"])
    XCTAssertEqual(connectionID(client), before &+ 1)
    client.abandonTurn()
    XCTAssertEqual(kinds(), ["connect_turn_reset"], "no open turn, nothing to replace")
    client.shutdown()
  }

  // MARK: An abandoned turn keeps a clean handshake (#27)

  func testAbandonKeepsACleanHandshakeTheTurnNeverWroteTo() {
    for smart in [true, false] {
      let (client, kinds) = offlineClient(smart: smart)
      client.connect(reason: "startup")
      let epoch = connectionID(client)
      client.startNewTurn()
      client.recoveryDrain()
      XCTAssertEqual(client.recoveryPending, 1, "smart=\(smart): activityStart is queued")
      client.abandonTurn()
      XCTAssertEqual(kinds(), ["connect_startup"], "smart=\(smart): the handshake is kept")
      XCTAssertEqual(connectionID(client), epoch, "smart=\(smart)")
      XCTAssertEqual(client.recoveryPending, 0, "smart=\(smart): queued writes are dropped")
      XCTAssertEqual(client.socketStateAtKeydown.state, "connecting", "smart=\(smart)")
      // The kept handshake completes normally and the next turn uses it.
      client.fixtureSetupComplete()
      XCTAssertTrue(client.isReady, "smart=\(smart)")
      client.shutdown()
    }
  }

  func testAbandonAfterAFailureReconnectsWithoutWaitingForBackoff() {
    let (client, kinds) = offlineClient()
    client.connect(reason: "startup")
    client.fixtureSetupComplete()
    let epoch = connectionID(client)
    client.connectionFailed(epoch: epoch, error: NSError(domain: "fixture", code: 1))
    XCTAssertEqual(kinds(), ["connect_startup", "lost_error"])
    client.startNewTurn()
    client.recoveryDrain()
    XCTAssertEqual(client.recoveryPending, 1, "nothing reached the failed socket")
    client.abandonTurn()
    XCTAssertEqual(
      kinds(), ["connect_startup", "lost_error", "connect_turn_reset"],
      "a failed socket waiting out its backoff is replaced at once")
    XCTAssertEqual(connectionID(client), epoch &+ 1)
    client.shutdown()
  }

  func testAbandonHonoursAGoAwayThatArrivedDuringTheTurn() {
    let (client, kinds) = offlineClient()
    client.connect(reason: "startup")
    let epoch = connectionID(client)
    client.startNewTurn()
    let goAway = try! JSONSerialization.data(withJSONObject: ["goAway": [:]])
    client.handleIncomingMessage(.data(goAway), epoch: epoch)
    XCTAssertTrue(deferredRotation(client), "the swap waits for the open turn")
    client.abandonTurn()
    XCTAssertEqual(kinds(), ["connect_startup", "connect_turn_reset"])
    XCTAssertEqual(connectionID(client), epoch &+ 1)
    XCTAssertFalse(deferredRotation(client))
    client.shutdown()
  }

  // MARK: A SMART turn's audio marks the session used

  /// A client on a ready socket whose writes the probe accepts and completes in order.
  private func readyClient(smart: Bool = true) -> (
    client: GeminiLiveClient, kinds: () -> [String], probe: LiveWriteProbe
  ) {
    let (client, kinds) = offlineClient(smart: smart)
    let probe = LiveWriteProbe()
    client.recoveryFixture(probe)
    client.recoveryReady()
    return (client, kinds, probe)
  }

  /// Runs one turn whose only text is an interim, sent while recording, then completed by
  /// the server. Returns what it delivered.
  private func completeInterimOnlyTurn(
    _ client: GeminiLiveClient, probe: LiveWriteProbe, text: String
  ) -> String? {
    client.startNewTurn()
    client.recoveryDrain()
    for index in probe.sent.indices { probe.finish(index) }
    client.recoveryDrain()
    var delivered: String?
    client.fixtureMessage(["interimInputTranscription": ["text": text]])
    client.fixtureCompletion { result in
      if case .success(let value) = result { delivered = value.text }
    }
    client.fixtureMessage(["turnComplete": true])
    return delivered
  }

  func testTurnStartKeepsAFreshSmartSessionThatNoTurnHasUsed() {
    let (client, kinds, probe) = readyClient()
    XCTAssertFalse(sessionUsed(client))
    let before = connectionID(client)
    client.startNewTurn()
    XCTAssertEqual(kinds(), [], "a fresh session is not replaced")
    XCTAssertEqual(connectionID(client), before)
    XCTAssertFalse(client.lastConnectionChangedDuringTurn)
    client.recoveryDrain()
    XCTAssertEqual(probe.sent.count, 1, "activityStart goes out on the fresh session")
    XCTAssertTrue(sessionUsed(client), "the turn's first write marks the session used")
    client.shutdown()
  }

  func testInterimOnlyTurnStillResetsTheSessionAtTheNextTurnStart() {
    let (client, kinds, probe) = readyClient()
    let before = connectionID(client)
    let release = holdSettleQueue(client)
    XCTAssertEqual(
      completeInterimOnlyTurn(client, probe: probe, text: "hello there"), "hello there")
    XCTAssertTrue(sessionUsed(client), "no final arrived, but the turn's audio did")
    XCTAssertEqual(kinds(), [], "the background reset is still queued")
    // A re-press before the queued reset runs starts on a new connection anyway.
    client.startNewTurn()
    XCTAssertEqual(kinds(), ["connect_turn_reset"])
    XCTAssertEqual(connectionID(client), before &+ 1)
    XCTAssertTrue(client.lastConnectionChangedDuringTurn)
    XCTAssertFalse(client.recoveryGap)
    release()
    client.settleQueue.sync {}
    XCTAssertEqual(kinds(), ["connect_turn_reset"], "the queued reset is stale and dropped")
    client.shutdown()
  }

  func testVerbatimTurnWritesDoNotMarkTheSessionUsed() {
    let (client, kinds, probe) = readyClient(smart: false)
    let before = connectionID(client)
    XCTAssertEqual(
      completeInterimOnlyTurn(client, probe: probe, text: "hello there"), "hello there")
    XCTAssertFalse(sessionUsed(client))
    client.startNewTurn()
    client.settleQueue.sync {}
    XCTAssertEqual(kinds(), [], "a VERBATIM session is reused")
    XCTAssertEqual(connectionID(client), before)
    client.shutdown()
  }

  // MARK: Earlier-turn prefix removal

  private func stripped(_ incoming: String, _ committed: String) -> String? {
    GeminiLiveClient.strippingSessionPrefix(incoming, committed: committed)
  }

  func testPrefixHelperRemovesAnExactPrefix() {
    XCTAssertEqual(stripped("Hello world. Next sentence.", "Hello world."), "Next sentence.")
    XCTAssertEqual(stripped("Hello world next", "Hello world"), "next")
  }

  func testPrefixHelperToleratesAnEditedTerminator() {
    XCTAssertEqual(stripped("Hello world, next.", "Hello world."), "next.")
    XCTAssertEqual(stripped("Hello world; and then more", "Hello world!"), "and then more")
    XCTAssertEqual(stripped("Hello world: next", "Hello world?"), "next")
    XCTAssertEqual(stripped("Hello world next.", "Hello world."), "next.")
    XCTAssertEqual(stripped("Hello world. Next.", "Hello world"), "Next.")
  }

  func testPrefixHelperFollowsAMultiTurnChain() {
    let first = "Send the report."
    let second = "Send the report. Copy the team."
    let third = "Send the report, copy the team, and book a room."
    XCTAssertEqual(stripped(second, first), "Copy the team.")
    XCTAssertNil(stripped(third, second), "a reworded earlier turn is not a prefix")
    let thirdVerbatim = "Send the report. Copy the team. Book a room."
    XCTAssertEqual(stripped(thirdVerbatim, second), "Book a room.")
  }

  func testPrefixHelperRequiresAWordBoundary() {
    XCTAssertNil(stripped("Google.com is the site", "Google"))
    XCTAssertNil(stripped("Test.swift compiles", "Test"))
    XCTAssertNil(stripped("Test.swift compiles", "Test."))
    XCTAssertNil(stripped("Hello worldly goods", "Hello world"))
    XCTAssertNil(stripped("Version 2.5 shipped", "Version 2."))
    // A dot inside the committed text is matched literally, and one that starts a new
    // word stays with that word.
    XCTAssertEqual(stripped("Open Google.com. Then search.", "Open Google.com."), "Then search.")
    XCTAssertEqual(stripped("Open the file. .swift sources", "Open the file."), ".swift sources")
  }

  func testPrefixHelperReturnsEmptyForAReplay() {
    XCTAssertEqual(stripped("Hello world.", "Hello world."), "")
    XCTAssertEqual(stripped("Hello world", "Hello world."), "")
    XCTAssertEqual(stripped("Hello world!", "Hello world."), "")
    XCTAssertEqual(stripped("  Hello world. \n", "Hello world."), "")
  }

  func testPrefixHelperIgnoresWhitespaceDifferences() {
    XCTAssertEqual(stripped("  Hello world.\n Next.  ", "Hello world."), "Next.")
    XCTAssertEqual(stripped("Hello  world.\nNext.", "Hello world. "), "Next.")
    XCTAssertEqual(stripped("Hello world. Next.", "Hello\n world."), "Next.")
    XCTAssertEqual(stripped("Hello world , next", "Hello world."), "next")
    XCTAssertNil(stripped("Helloworld. Next.", "Hello world."), "a missing space is a new word")
  }

  func testPrefixHelperReturnsNilWithoutAMatch() {
    XCTAssertNil(stripped("Something else entirely.", "Hello world."))
    XCTAssertNil(stripped("Hello", "Hello world."), "a shorter text does not contain the prefix")
    XCTAssertNil(stripped("hello world. Next.", "Hello world."), "case is part of the match")
    XCTAssertNil(stripped("", "Hello world."))
    XCTAssertNil(stripped("Anything at all.", "..."), "punctuation alone is no prefix")
    XCTAssertNil(stripped("Anything at all.", ""))
  }

  // MARK: Reused session safety net

  /// An empty key makes every connect a no-op, which stands in for a session that was not
  /// replaced between turns. With a key, every SMART turn that sent audio is followed by a
  /// new connection before the next turn opens (see the turn-start tests above), so this
  /// safety net has no production entry point to drive it through.
  private func reusedSessionClient(smart: Bool = true) -> GeminiLiveClient {
    let client = GeminiLiveClient(apiKey: "", smartTranscription: smart)
    XCTAssertEqual(completeTurn(client, final: "Hello world."), "Hello world.")
    return client
  }

  func testReusedSessionDeliversOnlyTheNewTurnsText() {
    let client = reusedSessionClient()
    XCTAssertEqual(committedSessionText(client), "Hello world.")
    client.startNewTurn()
    XCTAssertFalse(
      client.lastConnectionChangedDuringTurn, "a connect that never happened is not recorded")
    client.fixtureMessage(["interimInputTranscription": ["text": "next thing"]])
    XCTAssertEqual(client.fixtureText(), "next thing")
    var second: String?
    client.fixtureCompletion { result in
      if case .success(let value) = result { second = value.text }
    }
    client.fixtureMessage([
      "inputTranscription": ["text": "Hello world, next thing.\n"], "turnComplete": true,
    ])
    XCTAssertEqual(second, "next thing.")
    XCTAssertEqual(committedSessionText(client), "Hello world, next thing.")

    // The third turn is measured against everything the session has committed so far.
    client.startNewTurn()
    var third: String?
    client.fixtureCompletion { result in
      if case .success(let value) = result { third = value.text }
    }
    client.fixtureMessage([
      "inputTranscription": ["text": "Hello world, next thing. And a third."],
      "turnComplete": true,
    ])
    XCTAssertEqual(third, "And a third.")
    client.shutdown()
  }

  func testReusedSessionReplayAddsNoTextAndDoesNotFailTheTurn() {
    let client = reusedSessionClient()
    client.startNewTurn()
    client.fixtureMessage(["interimInputTranscription": ["text": "more words"]])
    var results = 0
    var second: String?
    client.fixtureCompletion { result in
      results += 1
      if case .success(let value) = result { second = value.text }
    }
    client.fixtureMessage(["inputTranscription": ["text": "Hello world."]])
    XCTAssertEqual(client.fixtureText(), "", "a replay of earlier turns is not this turn's text")
    XCTAssertFalse(client.recoveryGap)
    XCTAssertEqual(results, 0, "a replay does not settle the turn")
    client.fixtureMessage([
      "inputTranscription": ["text": "Hello world. More words."], "turnComplete": true,
    ])
    XCTAssertEqual(results, 1)
    XCTAssertEqual(second, "More words.")
    client.shutdown()
  }

  func testReusedSessionMismatchFailsACommittedLiveTurn() {
    let client = reusedSessionClient()
    var kinds: [String] = []
    client.onConnectionEvent = { kind, _, _ in kinds.append(kind) }
    var liveUpdates: [String] = []
    client.onLiveTextUpdate = { liveUpdates.append($0) }
    client.startNewTurn()
    var failures: [NSError] = []
    var successes = 0
    client.fixtureCompletion { result in
      switch result {
      case .success: successes += 1
      case .failure(let error): failures.append(error as NSError)
      }
    }
    client.fixtureMessage([
      "inputTranscription": ["text": "A rewritten opening, then new words."], "turnComplete": true,
    ])
    XCTAssertEqual(successes, 0, "text that cannot be separated is never delivered")
    XCTAssertEqual(failures.count, 1, "the live turn fails so the backup route settles it")
    XCTAssertEqual(failures.first?.domain, "Tok")
    XCTAssertEqual(failures.first?.code, -4)
    XCTAssertTrue(client.recoveryGap)
    XCTAssertFalse(client.canCommitTurn)
    XCTAssertFalse(client.isReady, "the socket that carried the stale text is retired")
    XCTAssertEqual(client.fixtureText(), "")
    XCTAssertEqual(liveUpdates, [], "the mixed transcript never reaches the HUD")
    XCTAssertEqual(kinds, ["lost_context_mismatch"], "a planned retirement, not a lost socket")

    // Further finals on the failed turn change nothing and report nothing.
    client.fixtureMessage(["inputTranscription": ["text": "Still not a continuation."]])
    XCTAssertEqual(failures.count, 1)
    XCTAssertEqual(kinds, ["lost_context_mismatch"])
    XCTAssertEqual(client.fixtureText(), "")
    client.shutdown()
  }

  func testReusedSessionMismatchDuringTheHoldMakesTheTurnUncommittable() {
    let client = reusedSessionClient()
    client.startNewTurn()
    XCTAssertTrue(client.canCommitTurn)
    client.fixtureMessage(["inputTranscription": ["text": "Unrelated words."]])
    XCTAssertTrue(client.recoveryGap)
    XCTAssertFalse(client.canCommitTurn, "the engine sends this turn straight to the backup route")
    var rejected = false
    client.fixtureBeginCommit { if case .failure = $0 { rejected = true } }
    XCTAssertTrue(rejected, "a commit attempted anyway fails at once")
    client.shutdown()
  }

  func testReusedVerbatimSessionKeepsFinalsAsSent() {
    let client = reusedSessionClient(smart: false)
    XCTAssertEqual(committedSessionText(client), "")
    client.startNewTurn()
    var second: String?
    client.fixtureCompletion { result in
      if case .success(let value) = result { second = value.text }
    }
    client.fixtureMessage([
      "inputTranscription": ["text": "Hello world. Said again."], "turnComplete": true,
    ])
    XCTAssertEqual(second, "Hello world. Said again.")
    client.shutdown()
  }

  // MARK: Whitespace

  func testWhitespaceOnlyPayloadsAreIgnoredAndTextReachesTheAccumulatorAsSent() {
    let client = GeminiLiveClient(apiKey: "")
    var liveUpdates: [String] = []
    client.onLiveTextUpdate = { liveUpdates.append($0) }
    client.fixtureOpen()
    client.fixtureMessage(["inputTranscription": ["text": " \n\t "]])
    client.fixtureMessage(["interimInputTranscription": ["text": "   "]])
    client.fixtureMessage(["inputAudioTranscription": ["text": "\n"]])
    XCTAssertEqual(client.fixtureText(), "")
    XCTAssertEqual(liveUpdates, [])
    client.fixtureMessage(["interimInputTranscription": ["text": "hello there"]])
    XCTAssertEqual(client.fixtureText(), "hello there")
    client.fixtureMessage(["inputTranscription": ["text": "Hello there.\n"]])
    XCTAssertEqual(client.fixtureText(), "Hello there.\n", "a final keeps its line break")
    client.fixtureMessage(["inputAudioTranscription": ["text": "Second sentence."]])
    XCTAssertEqual(client.fixtureText(), "Hello there.\nSecond sentence.")
    // A whitespace-only final gives way to the interim carried by the same message.
    client.fixtureMessage([
      "inputTranscription": ["text": "  "], "interimInputTranscription": ["text": "third"],
    ])
    XCTAssertEqual(client.fixtureText(), "Hello there.\nSecond sentence. third")
    XCTAssertEqual(liveUpdates.last, "Hello there.\nSecond sentence. third")
    client.shutdown()
  }

  // MARK: Finals within one turn

  private func turnText(smart: Bool, finals: [String]) -> String {
    let client = GeminiLiveClient(apiKey: "", smartTranscription: smart)
    client.fixtureOpen()
    for text in finals { client.fixtureMessage(["inputTranscription": ["text": text]]) }
    defer { client.shutdown() }
    return client.fixtureText()
  }

  func testALineBreakBetweenFinalsIsKept() {
    for smart in [true, false] {
      XCTAssertEqual(
        turnText(smart: smart, finals: ["Para one.\n", "Para two."]), "Para one.\nPara two.",
        "smart: \(smart)")
    }
  }

  func testSmartFinalThatRewritesTheJoinReplacesTheTurnText() {
    XCTAssertEqual(
      turnText(smart: true, finals: ["Hello world.", "Hello world, next sentence."]),
      "Hello world, next sentence.")
    XCTAssertEqual(
      turnText(
        smart: true,
        finals: [
          "Hello world.", "Hello world, next sentence.", "Hello world, next sentence; more.",
        ]
      ),
      "Hello world, next sentence; more.")
    // A rewrite earlier than the join is not an extension, so the segment rules apply and
    // no words are dropped.
    XCTAssertEqual(
      turnText(smart: true, finals: ["Hello world. Next.", "Hello world, next!"]),
      "Hello world. Next. Hello world, next!")
  }

  func testSmartFinalThatExtendsTheTurnTextExactlyStillReplacesIt() {
    XCTAssertEqual(
      turnText(smart: true, finals: ["Hello world.", "Hello world. Next sentence."]),
      "Hello world. Next sentence.")
  }

  func testSmartFinalsForSeparateSegmentsStillMerge() {
    XCTAssertEqual(
      turnText(smart: true, finals: ["First segment.", "Second segment."]),
      "First segment. Second segment.")
    XCTAssertEqual(
      turnText(smart: true, finals: ["Hello world.", "Hello world."]), "Hello world.",
      "a repeated final adds nothing")
  }

  func testVerbatimFinalsKeepTheSegmentRules() {
    XCTAssertEqual(
      turnText(smart: false, finals: ["Hello world.", "Hello world, next sentence."]),
      "Hello world. Hello world, next sentence.")
    XCTAssertEqual(
      turnText(smart: false, finals: ["Hello world.", "Hello world. Next sentence."]),
      "Hello world. Next sentence.")
    XCTAssertEqual(
      turnText(smart: false, finals: ["First segment.", "Second segment."]),
      "First segment. Second segment.")
  }

  func testReusedSessionRewrittenJoinWithinATurnReplacesTheTurnText() {
    let client = reusedSessionClient()
    client.startNewTurn()
    client.fixtureMessage(["inputTranscription": ["text": "Hello world. Send it."]])
    XCTAssertEqual(client.fixtureText(), "Send it.")
    var second: String?
    client.fixtureCompletion { result in
      if case .success(let value) = result { second = value.text }
    }
    client.fixtureMessage([
      "inputTranscription": ["text": "Hello world. Send it, then file it."], "turnComplete": true,
    ])
    XCTAssertEqual(second, "Send it, then file it.")
    client.shutdown()
  }

  // MARK: attemptSettle ordering

  func testAttemptSettleDeliversCompletionBeforeReconnecting() {
    let (client, kinds) = offlineClient(smart: false)
    client.connect(reason: "startup")
    client.recoveryReady()
    let before = connectionID(client)
    var epochAtCallback: UInt64?
    var eventsAtCallback: [String] = []
    client.fixtureOpen()
    client.fixtureCompletion { _ in
      epochAtCallback = self.connectionID(client)
      eventsAtCallback = kinds()
    }
    client.fixtureMessage(["inputTranscription": ["text": "Heuristic words."]])
    client.recoveryForceSettleAge()
    XCTAssertEqual(epochAtCallback, before, "completion runs before reconnect")
    XCTAssertEqual(eventsAtCallback, ["connect_startup"])
    client.settleQueue.sync {}
    XCTAssertEqual(connectionID(client), before &+ 1)
    XCTAssertEqual(kinds(), ["connect_startup", "connect_turn_reset"])
    client.shutdown()
  }

  func testImmediateKeyDownAfterAttemptSettleRotatesBeforeOpening() {
    let (client, kinds) = offlineClient(smart: false)
    client.connect(reason: "startup")
    client.recoveryReady()
    let before = connectionID(client)
    let release = holdSettleQueue(client)
    client.fixtureOpen()
    client.fixtureCompletion { _ in }
    client.fixtureMessage(["inputTranscription": ["text": "Heuristic words."]])
    client.recoveryForceSettleAge()
    XCTAssertEqual(connectionID(client), before)
    // Immediate re-press before queued async reset runs must still get a clean socket.
    client.startNewTurn()
    XCTAssertEqual(connectionID(client), before &+ 1)
    XCTAssertEqual(kinds(), ["connect_startup", "connect_turn_reset"])
    release()
    client.settleQueue.sync {}
    XCTAssertEqual(connectionID(client), before &+ 1, "stale queued reset is dropped")
    XCTAssertEqual(kinds(), ["connect_startup", "connect_turn_reset"])
    client.shutdown()
  }

  // MARK: Lenient Decodable message unpacking

  func testLenientDecodingToleratesMissingNullWrongTypedAndUnknownFields() {
    let (client, _) = offlineClient(smart: false)
    client.connect(reason: "startup")
    // Unknown fields and wrong-typed usageMetadata do not stop setup.
    client.fixtureServerMessage([
      "setupComplete": [:],
      "unknownTopLevel": [1, 2, 3],
      "usageMetadata": [
        "promptTokenCount": "not-an-int",
        "responseTokenCount": 7,
        "candidatesTokenCount": true,
        "extraKey": ["nested": 1],
      ],
    ])
    XCTAssertTrue(client.isReady)

    // Non-object error is ignored; non-object serverContent is ignored.
    client.fixtureServerMessage(["error": "wrong-type", "serverContent": 123])
    XCTAssertTrue(client.isReady)

    // modelTurn.parts skips malformed elements while keeping valid text parts.
    client.fixtureOpen()
    client.fixtureServerMessage([
      "serverContent": [
        "modelTurn": [
          "parts": ["bad", 42, NSNull(), ["text": 99], ["text": "Hello "], ["text": "world"]]
        ],
        "turnComplete": false,
      ]
    ])
    XCTAssertEqual(client.fixtureText(), "Hello world")

    var completed: String?
    client.fixtureCompletion { if case .success(let value) = $0 { completed = value.text } }
    client.fixtureServerMessage([
      "serverContent": [
        "outputTranscription": ["text": "!", "extra": true],
        "generationComplete": true,
      ]
    ])
    XCTAssertEqual(completed, "Hello world!")

    // Non-object inputTranscription does not trigger authoritative empty final.
    client.fixtureOpen()
    client.fixtureMessage(["inputTranscription": ["text": "Keep me."]])
    client.fixtureMessage(["inputTranscription": NSNull()])
    XCTAssertEqual(client.fixtureText(), "Keep me.")

    client.shutdown()
  }

  func testExplicitNullNeverSetsAProtocolMarker() {
    let (client, _) = offlineClient(smart: false)
    client.connect(reason: "startup")
    client.fixtureServerMessage(["setupComplete": NSNull()])
    XCTAssertFalse(client.isReady, "null setupComplete is an unset field")
    client.fixtureServerMessage(["setupComplete": [:]])
    XCTAssertTrue(client.isReady)

    client.fixtureServerMessage(["goAway": NSNull()])
    XCTAssertTrue(client.isReady, "null goAway does not park an idle session")
    XCTAssertFalse(deferredRotation(client))

    client.fixtureOpen()
    var results = 0
    client.fixtureCompletion { _ in results += 1 }
    client.fixtureMessage([
      "inputTranscription": ["text": "Still talking."],
      "turnComplete": NSNull(), "generationComplete": NSNull(),
    ])
    XCTAssertEqual(results, 0, "null markers must not end the turn early")
    XCTAssertEqual(client.fixtureText(), "Still talking.")
    client.fixtureMessage(["turnComplete": true])
    XCTAssertEqual(results, 1)
    client.shutdown()
  }

  func testAnAudioOnlyModelTurnStillDeliversItsOutputTranscription() {
    let (client, _) = offlineClient(model: Self.conversationalModel)
    client.fixtureOpen()
    let audio = ["inlineData": ["mimeType": "audio/pcm", "data": "AAAA"]]
    client.fixtureMessage([
      "modelTurn": ["parts": [audio, audio]], "outputTranscription": ["text": "Spoken words"],
    ])
    XCTAssertEqual(client.fixtureText(), "Spoken words")
    client.fixtureMessage([
      "modelTurn": ["parts": [audio, ["text": " typed"]]],
      "outputTranscription": ["text": "duplicate"],
    ])
    XCTAssertEqual(client.fixtureText(), "Spoken words typed", "model text still takes priority")
    client.shutdown()
  }

  func testConversationalInputThenOutputTranscriptionDoesNotConcatenate() {
    let (client, _) = offlineClient(model: Self.conversationalModel)
    client.fixtureOpen()
    var delivered: String?
    client.fixtureCompletion { if case .success(let value) = $0 { delivered = value.text } }
    client.fixtureMessage(["inputTranscription": ["text": "send it"]])
    let audio = ["inlineData": ["mimeType": "audio/pcm", "data": "AAAA"]]
    client.fixtureMessage([
      "modelTurn": ["parts": [audio]],
      "outputTranscription": ["text": "Send it."],
      "turnComplete": true,
    ])
    XCTAssertEqual(delivered, "Send it.")
    client.shutdown()
  }

  func testConversationalLateInputTranscriptionDoesNotOverwriteOutputTranscription() {
    let (client, _) = offlineClient(model: Self.conversationalModel)
    client.fixtureOpen()
    var updates: [String] = []
    client.onLiveTextUpdate = { updates.append($0) }
    var delivered: String?
    client.fixtureCompletion { if case .success(let value) = $0 { delivered = value.text } }
    client.fixtureMessage(["outputTranscription": ["text": "Send it."]])
    client.fixtureMessage(["inputTranscription": ["text": "send it"], "turnComplete": true])
    XCTAssertEqual(delivered, "Send it.")
    XCTAssertEqual(updates, ["Send it."])
    client.shutdown()
  }

  func testConversationalSameFrameInputAndOutputTranscriptionUsesOutput() {
    let (client, _) = offlineClient(model: Self.conversationalModel)
    client.fixtureOpen()
    var delivered: String?
    client.fixtureCompletion { if case .success(let value) = $0 { delivered = value.text } }
    client.fixtureMessage([
      "inputTranscription": ["text": "send it"],
      "outputTranscription": ["text": "Send it."],
      "turnComplete": true,
    ])
    XCTAssertEqual(delivered, "Send it.")
    client.shutdown()
  }

  // MARK: Standby prewarmed SMART socket

  private func standbyClient() -> (
    client: GeminiLiveClient,
    connects: () -> [(task: URLSessionWebSocketTask, epoch: UInt64)],
    kinds: () -> [String],
    writes: LiveWriteProbe
  ) {
    let client = GeminiLiveClient(apiKey: "fixture-key", smartTranscription: true)
    let lock = NSLock()
    var recordedConnects: [(URLSessionWebSocketTask, UInt64)] = []
    var recordedKinds: [String] = []
    let probe = LiveWriteProbe()
    client.connectTransport = { task, epoch in
      lock.lock()
      recordedConnects.append((task, epoch))
      lock.unlock()
    }
    client.writeTransport = { _, text, completion in
      probe.accept(text, completion)
      completion(nil)
    }
    client.onConnectionEvent = { kind, _, _ in
      lock.lock()
      recordedKinds.append(kind)
      lock.unlock()
    }
    return (
      client,
      {
        lock.lock()
        defer { lock.unlock() }
        return recordedConnects
      },
      {
        lock.lock()
        defer { lock.unlock() }
        return recordedKinds
      },
      probe
    )
  }

  func testStandbyPreconnectsSwapsCleanlyAndUsesItsOwnAge() {
    let (client, connects, kinds, writes) = standbyClient()
    client.connect(reason: "startup")
    client.recoveryReady()
    let primaryEpoch = client.fixtureConnectionID
    XCTAssertEqual(connects().count, 1)

    // Starting a SMART turn pre-connects exactly one standby with a distinct epoch.
    client.startNewTurn()
    let standbyEntry = connects()[1]
    XCTAssertNotEqual(standbyEntry.epoch, primaryEpoch)
    XCTAssertEqual(connects().count, 2)
    client.sendAudioChunk(Data([1, 2, 3]))
    client.fixtureDrainWrites()

    // Mark standby ready and verify it never received any audio of turn 1.
    client.fixtureServerMessage(["setupComplete": [:]], epoch: standbyEntry.epoch)
    XCTAssertEqual(client.standby?.ready, true)
    XCTAssertEqual(client.fixtureConnectionID, primaryEpoch)
    XCTAssertEqual(kinds(), ["connect_startup"], "standby setup emits no primary event")

    // Complete turn 1; background turn_reset swaps directly to the ready standby.
    client.fixtureCompletion { _ in }
    client.fixtureMessage(["inputTranscription": ["text": "Turn one."], "turnComplete": true])
    client.settleQueue.sync {}
    XCTAssertEqual(client.fixtureConnectionID, primaryEpoch &+ 1)
    XCTAssertTrue(client.isReady, "swapped standby is already ready")
    XCTAssertTrue(client.webSocketTask === standbyEntry.task)
    XCTAssertNil(client.standby, "standby slot is empty after swap")
    XCTAssertFalse(sessionUsed(client), "swapped standby carries no context")
    XCTAssertEqual(committedSessionText(client), "")
    XCTAssertEqual(kinds(), ["connect_startup", "connect_turn_reset"])
    let remaining = client.sessionRemainingSeconds
    XCTAssertNotNil(remaining)
    XCTAssertLessThanOrEqual(remaining ?? 999, GeminiLiveClient.sessionLimitSeconds)
    XCTAssertEqual(connects().count, 2, "no third socket opened on swap")
    XCTAssertTrue(writes.sent.contains { $0.contains("AQID") })
    client.shutdown()
  }

  func testStandbyFailureIsSilentAndFallsBackToNormalConnect() {
    let (client, connects, kinds, _) = standbyClient()
    var authRejections = 0
    var setupRejections = 0
    client.onAuthRejected = { authRejections += 1 }
    client.onSetupRejected = { setupRejections += 1 }
    client.connect(reason: "startup")
    client.recoveryReady()
    client.startNewTurn()
    let standbyEntry = connects()[1]

    // Standby fails with an error message and connectionFailed; neither affects primary.
    client.fixtureServerMessage(
      ["error": ["message": "API key not valid."]], epoch: standbyEntry.epoch)
    client.connectionFailed(epoch: standbyEntry.epoch, error: NSError(domain: "fixture", code: 57))
    XCTAssertNil(client.standby)
    XCTAssertTrue(client.isReady, "primary stays ready")
    XCTAssertEqual(authRejections, 0)
    XCTAssertEqual(setupRejections, 0)
    XCTAssertEqual(kinds(), ["connect_startup"], "standby failure logs no primary loss")

    // turn_reset falls back cleanly to normal connect.
    client.fixtureCompletion { _ in }
    client.fixtureMessage(["inputTranscription": ["text": "Done."], "turnComplete": true])
    client.settleQueue.sync {}
    XCTAssertEqual(connects().count, 3)
    XCTAssertEqual(kinds(), ["connect_startup", "connect_turn_reset"])
    XCTAssertEqual(client.socketStateAtKeydown.state, "connecting")
    client.shutdown()
  }

  func testStandbyCancelledOnParkSystemWakeDisconnectShutdownAndNeverCreatesSecond() {
    for action in ["park", "wake", "disconnect", "shutdown"] {
      let (client, connects, _, _) = standbyClient()
      client.connect(reason: "startup")
      client.recoveryReady()
      client.startNewTurn()
      client.fixtureBeginCommit { _ in }
      XCTAssertEqual(connects().count, 2, "\(action): never opens a second standby")
      let task = connects()[1].task
      XCTAssertNotNil(client.standby)
      switch action {
      case "park":
        // End the open turn without triggering turn_reset so park() runs while standby exists.
        client.lock.lock()
        client.turnOpen = false
        client.isCommitting = false
        client.lock.unlock()
        client.park()
      case "wake": client.parkAfterSystemWake()
      case "disconnect": client.disconnect()
      default: client.shutdown()
      }
      XCTAssertNil(client.standby, "\(action): standby cleared")
      XCTAssertNotEqual(task.state, .running, "\(action): standby task cancelled")
      client.shutdown()
    }
  }

  func testStandbyCancelledOnPrimaryAuthRejectionStop() {
    let (client, connects, _, _) = standbyClient()
    var authRejections = 0
    client.onAuthRejected = { authRejections += 1 }
    client.connect(reason: "startup")
    client.recoveryReady()
    client.startNewTurn()
    XCTAssertEqual(connects().count, 2)
    XCTAssertNotNil(client.standby)
    let standbyTask = connects()[1].task
    client.fixtureServerMessage(["error": ["message": "API key not valid."]])
    XCTAssertNil(client.standby, "primary loss discards standby")
    XCTAssertNotEqual(standbyTask.state, .running)
    // Two more primary rejections trigger the auth stop with no standby created.
    for _ in 0..<2 {
      client.connect(expectedConnection: client.fixtureConnectionID)
      client.fixtureServerMessage(["error": ["message": "API key not valid."]])
    }
    XCTAssertEqual(authRejections, 1)
    XCTAssertNil(client.standby)
    client.shutdown()
  }

  /// A client with turn one open on a ready primary and its standby dialed.
  private func openTurnWithStandby() -> (
    client: GeminiLiveClient, standby: (task: URLSessionWebSocketTask, epoch: UInt64),
    connects: () -> [(task: URLSessionWebSocketTask, epoch: UInt64)], kinds: () -> [String],
    writes: LiveWriteProbe
  ) {
    let (client, connects, kinds, writes) = standbyClient()
    client.connect(reason: "startup")
    client.recoveryReady()
    client.startNewTurn()
    client.fixtureDrainWrites()
    return (client, connects()[1], connects, kinds, writes)
  }

  private func message(_ fields: [String: Any]) -> URLSessionWebSocketTask.Message {
    .data(try! JSONSerialization.data(withJSONObject: fields))
  }

  /// Cancellation lands asynchronously. A task that was dropped without it stays suspended.
  private func assertCloses(
    _ tasks: [URLSessionWebSocketTask], file: StaticString = #filePath, line: UInt = #line
  ) {
    let deadline = Date(timeIntervalSinceNow: 5)
    while tasks.contains(where: { $0.state != .completed }), Date() < deadline { usleep(500) }
    XCTAssertEqual(tasks.filter { $0.state != .completed }.count, 0, file: file, line: line)
  }

  private func finishTurnOne(_ client: GeminiLiveClient) {
    client.fixtureCompletion { _ in }
    client.fixtureMessage(["inputTranscription": ["text": "Turn one."], "turnComplete": true])
    client.settleQueue.sync {}
  }

  func testAFrameReadBeforePromotionActsOnThePromotedPrimary() {
    // Each frame carries the standby epoch its receive loop captured before the promotion.
    for fields in [["goAway": [:]], ["error": ["message": "internal"]]] as [[String: Any]] {
      let (client, standby, _, kinds, _) = openTurnWithStandby()
      client.fixtureServerMessage(["setupComplete": [:]], epoch: standby.epoch)
      finishTurnOne(client)
      XCTAssertTrue(client.webSocketTask === standby.task)
      XCTAssertTrue(client.isReady)
      client.handleIncomingMessage(message(fields), epoch: standby.epoch, task: standby.task)
      XCTAssertEqual(client.socketStateAtKeydown.state, "parked", "\(fields.keys)")
      XCTAssertFalse(client.isReady)
      XCTAssertEqual(kinds().count, 3, "the loss is reported once: \(kinds())")
      client.shutdown()
    }
  }

  func testASendFailureCapturedBeforePromotionFailsThePromotedPrimary() {
    let (client, standby, _, kinds, _) = openTurnWithStandby()
    finishTurnOne(client)
    XCTAssertTrue(client.webSocketTask === standby.task)
    client.connectionFailed(
      epoch: standby.epoch, error: NSError(domain: "fixture", code: 57), task: standby.task)
    XCTAssertNil(client.webSocketTask)
    XCTAssertEqual(kinds().last, "lost_error")
    client.shutdown()
  }

  func testGoAwayRacingPromotionIsNeverDropped() {
    for _ in 0..<200 {
      let (client, standby, _, _, _) = openTurnWithStandby()
      client.fixtureServerMessage(["setupComplete": [:]], epoch: standby.epoch)
      let epoch = connectionID(client)
      client.lock.withLock { client.turnOpen = false }
      let goAway = message(["goAway": [:]])
      DispatchQueue.concurrentPerform(iterations: 2) { index in
        if index == 0 {
          client.connect(expectedConnection: epoch, reason: "turn_reset")
        } else {
          client.handleIncomingMessage(goAway, epoch: standby.epoch, task: standby.task)
        }
      }
      // Either order is legal, but a socket the service is closing must never stay primary.
      XCTAssertFalse(client.webSocketTask === standby.task)
      XCTAssertNil(client.standby)
      client.shutdown()
    }
  }

  func testAStandbyHandshakeInFlightIsAdoptedInsteadOfDialingAThirdSocket() {
    let (client, standby, connects, kinds, writes) = openTurnWithStandby()
    finishTurnOne(client)
    XCTAssertTrue(client.webSocketTask === standby.task)
    XCTAssertFalse(client.isReady, "its setup has not been answered yet")
    XCTAssertNil(client.standby)
    XCTAssertEqual(connects().count, 2, "no third socket")
    XCTAssertEqual(kinds(), ["connect_startup", "connect_turn_reset"])

    // The next turn queues and commits behind the handshake, as it does when waking from park.
    client.startNewTurn()
    client.sendAudioChunk(Data([4, 5, 6]))
    XCTAssertTrue(client.canCommitTurn)
    var delivered: String?
    client.commitTurn { if case .success(let value) = $0 { delivered = value.text } }
    client.fixtureDrainWrites()
    XCTAssertFalse(writes.sent.contains { $0.contains("BAUG") }, "audio waits for the handshake")
    client.handleIncomingMessage(
      message(["setupComplete": [:]]), epoch: standby.epoch, task: standby.task)
    client.fixtureDrainWrites()
    XCTAssertTrue(client.isReady)
    XCTAssertTrue(writes.sent.contains { $0.contains("BAUG") })
    client.fixtureMessage(["inputTranscription": ["text": "Turn two."], "turnComplete": true])
    XCTAssertEqual(delivered, "Turn two.")
    client.shutdown()
  }

  func testAStandbyWaitsForTheRetiredSocketToClose() {
    let (client, standby, connects, _, _) = openTurnWithStandby()
    client.fixtureServerMessage(["setupComplete": [:]], epoch: standby.epoch)
    let retired = connectionID(client)
    finishTurnOne(client)
    client.startNewTurn()
    XCTAssertEqual(connects().count, 2, "the retired socket still holds the second slot")
    client.expireRetiredSession(epoch: retired)
    XCTAssertEqual(connects().count, 3)
    XCTAssertNotNil(client.standby)
    client.shutdown()
  }

  func testAbandoningATurnThatSentNothingClosesTheStandby() {
    let (client, connects, kinds, _) = standbyClient()
    client.connect(reason: "startup")
    client.recoveryReady()
    // Hold the write queue so activityStart never reaches the socket, as in a micro-click.
    client.sendQueue.suspend()
    client.startNewTurn()
    let standbyTask = connects()[1].task
    client.abandonTurn()
    client.sendQueue.resume()
    XCTAssertNil(client.standby)
    assertCloses([standbyTask])
    XCTAssertTrue(client.isReady, "the unused primary is kept")
    XCTAssertEqual(kinds(), ["connect_startup"])
    client.shutdown()
  }

  func testParkingClosesAStandbyThatOutlivedItsPrimary() {
    let (client, standby, _, _, _) = openTurnWithStandby()
    client.lock.withLock {
      client.turnOpen = false
      client.webSocketTask = nil
    }
    XCTAssertFalse(client.hasPendingReconnect)
    client.park()
    XCTAssertNil(client.standby)
    assertCloses([standby.task])
    client.shutdown()
  }

  func testShutdownDuringStandbyConnectCancelsTheTask() {
    let (client, _, _, _) = standbyClient()
    var opened: [URLSessionWebSocketTask] = []
    client.connectTransport = { [weak client] task, _ in
      opened.append(task)
      if opened.count == 2 { client?.shutdown() }
    }
    client.connect(reason: "startup")
    client.recoveryReady()
    client.startNewTurn()
    XCTAssertEqual(opened.count, 2)
    XCTAssertNil(client.standby)
    assertCloses(opened)
    client.abandonTurn()
    client.startNewTurn()
    XCTAssertEqual(opened.count, 2, "nothing dials after shutdown")
  }

  func testShutdownRacingStandbyConnectLeavesNoSocketOpen() {
    var tasks: [URLSessionWebSocketTask] = []
    for _ in 0..<100 {
      let (client, connects, _, _) = standbyClient()
      client.connect(reason: "startup")
      client.recoveryReady()
      DispatchQueue.concurrentPerform(iterations: 2) { index in
        if index == 0 { client.startNewTurn() } else { client.shutdown() }
      }
      XCTAssertNil(client.standby)
      XCTAssertNil(client.webSocketTask)
      tasks += connects().map(\.task)
    }
    assertCloses(tasks)
  }

  func testRapidConsecutiveSmartCompletionsEvictOldRetiredSocketAndCapAtTwo() {
    let (client, standbyB, connects, _, _) = openTurnWithStandby()
    let socketA = connects()[0].task
    let epochA = connectionID(client)
    client.fixtureServerMessage(["setupComplete": [:]], epoch: standbyB.epoch)

    func liveSocketCount() -> Int {
      client.lock.withLock {
        (client.webSocketTask != nil ? 1 : 0) + client.retiredSessions.count
          + (client.standby != nil ? 1 : 0)
      }
    }

    // Complete turn 1: A is retired, standby B is promoted to primary.
    finishTurnOne(client)
    XCTAssertTrue(client.webSocketTask === standbyB.task)
    XCTAssertEqual(client.retiredSessions.count, 1)
    XCTAssertNotNil(client.retiredSessions[epochA])
    XCTAssertEqual(liveSocketCount(), 2)

    // Before A's 750 ms grace expires, start and complete turn 2: B is retired, C is dialed.
    let epochB = connectionID(client)
    client.startNewTurn()
    XCTAssertEqual(connects().count, 2, "no standby while A is retired")
    client.fixtureDrainWrites()
    client.fixtureCompletion { _ in }
    client.fixtureMessage(["inputTranscription": ["text": "Turn two."], "turnComplete": true])
    client.settleQueue.sync {}

    XCTAssertEqual(connects().count, 3)
    XCTAssertTrue(client.webSocketTask === connects()[2].task)
    XCTAssertEqual(client.retiredSessions.count, 1, "at most one retired socket stays open")
    XCTAssertNil(client.retiredSessions[epochA], "socket A must be evicted")
    XCTAssertNotNil(client.retiredSessions[epochB], "only socket B stays retired")
    XCTAssertLessThanOrEqual(liveSocketCount(), 2)
    assertCloses([socketA])

    // A stale expiry callback for A must not touch B.
    client.expireRetiredSession(epoch: epochA)
    XCTAssertEqual(client.retiredSessions.count, 1)
    XCTAssertNotNil(client.retiredSessions[epochB])
    client.shutdown()
  }
}
