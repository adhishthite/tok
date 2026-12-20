// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation
import XCTest

@testable import TokEngine

/// VAD_MODE=hybrid is an experimental arm: server speech detection stays on, the release is
/// signalled with audioStreamEnd, and text the service finalized during the hold can settle the
/// turn at once. The default manual mode must not notice that it exists.
final class LiveHybridVADTests: XCTestCase {
  private typealias Outcome = Result<(text: String, firstTokenMs: Double, totalMs: Double), Error>

  private var kinds: [String] = []
  private let kindsLock = NSLock()

  /// A ready client off the network whose writes succeed at once and are recorded.
  private func readyClient(
    _ probe: LiveWriteProbe, vadMode: String?, smart: Bool = true, aligned: Bool = true
  ) -> GeminiLiveClient {
    let client =
      vadMode.map {
        GeminiLiveClient(
          apiKey: "fixture-key", model: "gemini-transcribe-live-1", smartTranscription: smart,
          vadMode: $0, endpointAligned: aligned)
      }
      ?? GeminiLiveClient(
        apiKey: "fixture-key", model: "gemini-transcribe-live-1", smartTranscription: smart,
        endpointAligned: aligned)
    client.connectTransport = { _, _ in }
    client.writeTransport = { _, text, completion in
      probe.accept(text, completion)
      completion(nil)
    }
    client.onConnectionEvent = { [weak self] kind, _, _ in
      self?.kindsLock.lock()
      self?.kinds.append(kind)
      self?.kindsLock.unlock()
    }
    client.connect()
    client.recoveryReady()
    return client
  }

  private func lost(_ kind: String) -> Bool {
    kindsLock.lock()
    defer { kindsLock.unlock() }
    return kinds.contains(kind)
  }

  /// A 440 Hz tone at a speaking level, or room tone near -70 dBFS.
  private func audio(milliseconds: Int, speech: Bool) -> Data {
    let amplitude = speech ? 4000.0 : 15.0
    var data = Data()
    for index in 0..<(milliseconds * 16) {
      let sample = Int16(amplitude * sin(Double(index) * 2 * .pi * 440 / 16_000))
      withUnsafeBytes(of: sample.littleEndian) { data.append(contentsOf: $0) }
    }
    return data
  }

  private func say(_ client: GeminiLiveClient, milliseconds: Int = 600) {
    client.sendAudioChunk(audio(milliseconds: milliseconds, speech: true))
  }

  private func pause(_ client: GeminiLiveClient, milliseconds: Int = 800) {
    client.sendAudioChunk(audio(milliseconds: milliseconds, speech: false))
  }

  /// Commits and returns once the end signal has been written.
  private func commit(_ client: GeminiLiveClient) -> (
    done: XCTestExpectation, outcome: () -> Outcome?
  ) {
    let done = expectation(description: "commit settles")
    let lock = NSLock()
    var result: Outcome?
    client.commitTurn { value in
      lock.lock()
      XCTAssertNil(result, "a turn settles once")
      result = value
      lock.unlock()
      done.fulfill()
    }
    client.fixtureDrainWrites()
    return (
      done,
      {
        lock.lock()
        defer { lock.unlock() }
        return result
      }
    )
  }

  private func text(_ outcome: Outcome?) -> String? {
    guard case .success(let payload) = outcome else { return nil }
    return payload.text
  }

  private func realtimeInputConfig(_ client: GeminiLiveClient) throws -> [String: Any]? {
    let setup = try XCTUnwrap(client.setupPayload()["setup"] as? [String: Any])
    return setup["realtimeInputConfig"] as? [String: Any]
  }

  /// Every frame sent this turn except audio.
  private func signals(_ probe: LiveWriteProbe) -> [String] {
    probe.sent.filter { !$0.contains("\"audio\"") }
  }

  // MARK: Wire frames

  func testManualModeIsTheDefaultAndIsUnchanged() throws {
    for mode in [nil, "manual"] {
      let probe = LiveWriteProbe()
      let client = readyClient(probe, vadMode: mode)
      let config = try XCTUnwrap(try realtimeInputConfig(client))
      XCTAssertEqual(
        config as NSDictionary, ["automaticActivityDetection": ["disabled": true]] as NSDictionary)
      client.startNewTurn()
      say(client)
      let commit = commit(client)
      XCTAssertEqual(
        signals(probe),
        [#"{"realtimeInput":{"activityStart":{}}}"#, #"{"realtimeInput":{"activityEnd":{}}}"#])
      client.fixtureMessage(["inputTranscription": ["text": "Hello."], "turnComplete": true])
      wait(for: [commit.done], timeout: 2)
      XCTAssertEqual(text(commit.outcome()), "Hello.")
      XCTAssertEqual(client.lastSettlePath, "server_turn_complete")
      client.shutdown()
    }
  }

  func testManualModeIgnoresAFinalFromTheHoldWhenItSettles() {
    let client = readyClient(LiveWriteProbe(), vadMode: "manual")
    client.startNewTurn()
    say(client)
    client.fixtureMessage(["inputTranscription": ["text": "Hello."], "turnComplete": true])
    pause(client)
    let commit = commit(client)
    XCTAssertNil(commit.outcome(), "manual mode still waits for the server's answer")
    client.fixtureMessage(["turnComplete": true])
    wait(for: [commit.done], timeout: 2)
    XCTAssertEqual(client.lastSettlePath, "server_turn_complete")
    client.shutdown()
  }

  func testHybridLeavesServerDetectionOnAndEndsWithAudioStreamEndAlone() throws {
    for aligned in [true, false] {
      let probe = LiveWriteProbe()
      let client = readyClient(probe, vadMode: "hybrid", aligned: aligned)
      XCTAssertNil(try realtimeInputConfig(client), "server detection is on by default")
      client.startNewTurn()
      say(client)
      let commit = commit(client)
      XCTAssertEqual(signals(probe), [#"{"realtimeInput":{"audioStreamEnd":true}}"#])
      client.fixtureMessage(["inputTranscription": ["text": "Hello."], "turnComplete": true])
      wait(for: [commit.done], timeout: 2)
      XCTAssertEqual(text(commit.outcome()), "Hello.")
      client.shutdown()
    }
  }

  func testConversationalModelsKeepManualMarkersInHybridMode() {
    let client = GeminiLiveClient(apiKey: "", model: "gemini-live-1", vadMode: "hybrid")
    let setup = client.setupPayload()["setup"] as? [String: Any]
    let config = setup?["realtimeInputConfig"] as? [String: Any]
    let detection = config?["automaticActivityDetection"] as? [String: Any]
    XCTAssertEqual(detection?["disabled"] as? Bool, true)
  }

  // MARK: Finalized before the release

  func testAFinalFromATrailingPauseSettlesOnRelease() {
    for smart in [true, false] {
      let client = readyClient(LiveWriteProbe(), vadMode: "hybrid", smart: smart)
      let before = client.fixtureConnectionID
      client.startNewTurn()
      say(client)
      pause(client)
      client.fixtureMessage(["inputTranscription": ["text": "Ship the report."]])
      client.fixtureMessage(["turnComplete": true])
      pause(client, milliseconds: 200)
      let commit = commit(client)
      XCTAssertEqual(
        text(commit.outcome()), "Ship the report.", "smart=\(smart): settles with the end signal")
      wait(for: [commit.done], timeout: 2)
      client.settleQueue.sync {}
      XCTAssertEqual(client.lastSettlePath, "pre_release_final")
      XCTAssertNotEqual(
        client.fixtureConnectionID, before, "a late reply cannot reach the next turn")
      client.shutdown()
    }
  }

  func testAFinalWithoutATurnCompleteAlsoSettlesOnRelease() {
    let client = readyClient(LiveWriteProbe(), vadMode: "hybrid")
    client.startNewTurn()
    say(client)
    pause(client)
    client.fixtureMessage(["inputTranscription": ["text": "Ship it."]])
    let commit = commit(client)
    XCTAssertEqual(text(commit.outcome()), "Ship it.")
    wait(for: [commit.done], timeout: 2)
    client.shutdown()
  }

  func testLateRepliesToASettledTurnNeverReachTheNextOne() {
    let client = readyClient(LiveWriteProbe(), vadMode: "hybrid", smart: false)
    client.startNewTurn()
    say(client)
    pause(client)
    client.fixtureMessage(["inputTranscription": ["text": "First."], "turnComplete": true])
    let old = client.fixtureConnectionID
    let commit = commit(client)
    wait(for: [commit.done], timeout: 2)
    client.startNewTurn()
    client.fixtureServerMessage(
      ["serverContent": ["inputTranscription": ["text": "First."], "turnComplete": true]],
      epoch: old)
    XCTAssertEqual(client.fixtureText(), "")
    client.shutdown()
  }

  // MARK: Speech after an early final

  func testSpeechAfterAnEarlyFinalSettlesWithTheWholeTranscript() {
    for smart in [true, false] {
      let client = readyClient(LiveWriteProbe(), vadMode: "hybrid", smart: smart)
      client.startNewTurn()
      say(client)
      pause(client)
      client.fixtureMessage(["inputTranscription": ["text": "Hello there."], "turnComplete": true])
      say(client)
      client.fixtureMessage(["interimInputTranscription": ["text": "send it"]])
      XCTAssertEqual(client.fixtureText(), "Hello there. send it")
      let commit = commit(client)
      XCTAssertNil(commit.outcome(), "interim text is not trusted on release")
      // SMART restates the document, VERBATIM sends the new segment alone.
      let final = smart ? "Hello there. Send it today." : "Send it today."
      client.fixtureMessage(["inputTranscription": ["text": final], "turnComplete": true])
      wait(for: [commit.done], timeout: 2)
      XCTAssertEqual(text(commit.outcome()), "Hello there. Send it today.")
      XCTAssertEqual(client.lastSettlePath, "server_turn_complete")
      client.shutdown()
    }
  }

  func testUnansweredSpeechIsNotDroppedByAnEarlyFinalOrItsLateCompletion() {
    let client = readyClient(LiveWriteProbe(), vadMode: "hybrid")
    client.startNewTurn()
    say(client)
    pause(client)
    client.fixtureMessage(["inputTranscription": ["text": "Hello there."]])
    say(client, milliseconds: 200)
    let commit = commit(client)
    XCTAssertNil(commit.outcome(), "the service has not read the last word yet")
    client.fixtureMessage(["turnComplete": true])
    XCTAssertNil(commit.outcome(), "this completes the earlier segment, not the commit")
    client.fixtureMessage([
      "inputTranscription": ["text": "Hello there, John."], "turnComplete": true,
    ])
    wait(for: [commit.done], timeout: 2)
    XCTAssertEqual(text(commit.outcome()), "Hello there, John.")
    client.shutdown()
  }

  func testSpeechThatNeverComesBackFailsTheLiveTurn() {
    let client = readyClient(LiveWriteProbe(), vadMode: "hybrid")
    client.startNewTurn()
    say(client)
    pause(client)
    client.fixtureMessage(["inputTranscription": ["text": "Hello there."], "turnComplete": true])
    say(client)
    let commit = commit(client)
    client.recoveryForceSettleAge()
    wait(for: [commit.done], timeout: 2)
    guard case .failure(let error)? = commit.outcome() else {
      return XCTFail("a transcript known to be short must go to the backup route")
    }
    XCTAssertEqual((error as NSError).code, -4)
    XCTAssertFalse(client.canCommitTurn)
    client.shutdown()
  }

  /// Interim text that continues past an early final clears that final's position, so nothing but
  /// the interim itself says that words are still owed.
  private func turnWithOpenInterim(_ client: GeminiLiveClient) -> (
    done: XCTestExpectation, outcome: () -> Outcome?
  ) {
    client.startNewTurn()
    say(client)
    pause(client)
    client.fixtureMessage(["inputTranscription": ["text": "Hello there."], "turnComplete": true])
    say(client)
    client.fixtureMessage(["interimInputTranscription": ["text": "send"]])
    let commit = commit(client)
    // Past the 0.90 s wait for a first answer, short of the 2.20 s ceiling.
    client.lock.lock()
    client.commitWritesCompletedAt = ProcessInfo.processInfo.systemUptime - 1.2
    let turn = client.turnID
    client.lock.unlock()
    client.attemptSettle(turn: turn)
    XCTAssertNil(commit.outcome(), "a partial interim must not be pasted as the whole turn")
    return commit
  }

  func testAnInterimAfterAnEarlyFinalWaitsForTheWholeTranscript() {
    for smart in [true, false] {
      let client = readyClient(LiveWriteProbe(), vadMode: "hybrid", smart: smart)
      let commit = turnWithOpenInterim(client)
      let final = smart ? "Hello there. Send it today." : "Send it today."
      client.fixtureMessage(["inputTranscription": ["text": final], "turnComplete": true])
      wait(for: [commit.done], timeout: 2)
      XCTAssertEqual(text(commit.outcome()), "Hello there. Send it today.")
      client.shutdown()
    }
  }

  func testAnInterimAfterAnEarlyFinalThatIsNeverFinalizedFailsTheLiveTurn() {
    let client = readyClient(LiveWriteProbe(), vadMode: "hybrid")
    let commit = turnWithOpenInterim(client)
    client.recoveryForceSettleAge()
    wait(for: [commit.done], timeout: 2)
    guard case .failure(let error)? = commit.outcome() else {
      return XCTFail("a partial transcript must go to the backup route")
    }
    XCTAssertEqual((error as NSError).code, -4)
    client.shutdown()
  }

  func testPostCommitInterimCannotAnswerOutstandingSpeech() {
    let client = readyClient(LiveWriteProbe(), vadMode: "hybrid")
    defer { client.shutdown() }
    let commit = turnWithOpenInterim(client)
    client.fixtureMessage(["interimInputTranscription": ["text": "send it"]])
    // Allow the 600 ms quiet timer to fire before the 2.2 s hard deadline.
    let quiet = expectation(description: "interim quiet window elapsed")
    client.settleQueue.asyncAfter(deadline: .now() + 0.75) { quiet.fulfill() }
    wait(for: [quiet], timeout: 2)
    XCTAssertNil(commit.outcome())
    client.recoveryForceSettleAge()
    wait(for: [commit.done], timeout: 2)
    guard case .failure(let error)? = commit.outcome() else { return XCTFail("expected fallback") }
    XCTAssertEqual((error as NSError).code, -4)
  }

  func testPostFinalInterimReArmsSpeechAwaitsFinal() {
    let client = readyClient(LiveWriteProbe(), vadMode: "hybrid")
    defer { client.shutdown() }
    client.startNewTurn()
    say(client)
    let commit = commit(client)
    // First post-commit final clears speechAwaitsFinal; a second segment's interim must re-arm it.
    client.fixtureMessage(["inputTranscription": ["text": "First clause."]])
    client.fixtureMessage(["interimInputTranscription": ["text": "second"]])
    let quiet = expectation(description: "interim quiet window elapsed")
    client.settleQueue.asyncAfter(deadline: .now() + 0.75) { quiet.fulfill() }
    wait(for: [quiet], timeout: 2)
    XCTAssertNil(commit.outcome(), "speculative interim after a final must not settle early")
    client.recoveryForceSettleAge()
    wait(for: [commit.done], timeout: 2)
    guard case .failure(let error)? = commit.outcome() else { return XCTFail("expected fallback") }
    XCTAssertEqual((error as NSError).code, -4)
  }

  func testASmartEditAfterAPauseReplacesTheEarlierText() {
    let client = readyClient(LiveWriteProbe(), vadMode: "hybrid")
    client.startNewTurn()
    say(client)
    pause(client)
    client.fixtureMessage(["inputTranscription": ["text": "Meet on Monday."], "turnComplete": true])
    say(client)
    let commit = commit(client)
    client.fixtureMessage([
      "inputTranscription": ["text": "Meet on Tuesday."], "turnComplete": true,
    ])
    wait(for: [commit.done], timeout: 2)
    XCTAssertEqual(text(commit.outcome()), "Meet on Tuesday.")
    client.shutdown()
  }

  func testACompletionThatLandsAfterTheReleaseStillEndsTheEarlierSegment() {
    let client = readyClient(LiveWriteProbe(), vadMode: "hybrid")
    client.startNewTurn()
    say(client)
    pause(client)
    client.fixtureMessage(["inputTranscription": ["text": "Meet on Monday."]])
    say(client)
    let commit = commit(client)
    client.fixtureMessage(["turnComplete": true])
    client.fixtureMessage([
      "inputTranscription": ["text": "Meet on Tuesday."], "turnComplete": true,
    ])
    wait(for: [commit.done], timeout: 2)
    XCTAssertEqual(text(commit.outcome()), "Meet on Tuesday.")
    client.shutdown()
  }

  func testEarlierSegmentFinalDuringBlockedAudioWriteDoesNotSettleEarly() {
    let probe = LiveWriteProbe()
    let client = GeminiLiveClient(
      apiKey: "fixture-key", model: "gemini-transcribe-live-1", smartTranscription: true,
      vadMode: "hybrid", endpointAligned: true)
    client.connectTransport = { _, _ in }
    client.writeTransport = { _, text, completion in probe.accept(text, completion) }
    client.connect()
    client.recoveryReady()
    client.startNewTurn()

    // First speech chunk completes normally.
    say(client)
    client.recoveryDrain()
    XCTAssertEqual(probe.sent.count, 1)
    probe.finish(0)
    client.recoveryDrain()

    // Second speech chunk stays blocked in flight when commitTurn runs.
    say(client)
    client.recoveryDrain()
    XCTAssertEqual(probe.sent.count, 2)

    let done = expectation(description: "commit waits for final segment")
    let lock = NSLock()
    var outcome: Outcome?
    client.commitTurn { value in
      lock.lock()
      XCTAssertNil(outcome, "a turn settles once")
      outcome = value
      lock.unlock()
      done.fulfill()
    }
    client.recoveryDrain()
    XCTAssertEqual(probe.sent.count, 2, "audioStreamEnd waits behind the blocked audio write")

    // An earlier segment final and turnComplete arrive before final audio is sent.
    client.fixtureMessage(["inputTranscription": ["text": "first words"], "turnComplete": true])

    // Unblock audio 2 and complete the queued audioStreamEnd frame.
    probe.finish(1)
    client.recoveryDrain()
    XCTAssertEqual(probe.sent.count, 3)
    XCTAssertTrue(probe.sent[2].contains("audioStreamEnd"))
    probe.finish(2)
    client.recoveryDrain()

    let afterWrites: Outcome? = lock.withLock { outcome }
    XCTAssertNil(afterWrites, "must not settle early with only the earlier segment")

    client.fixtureMessage([
      "inputTranscription": ["text": "first words and final words"], "turnComplete": true,
    ])
    wait(for: [done], timeout: 2)
    XCTAssertEqual(text(lock.withLock { outcome }), "first words and final words")
    XCTAssertEqual(client.lastSettlePath, "server_turn_complete")
    client.shutdown()
  }

  func testPreTerminalFinalWithNoUnsentSpeechSettlesImmediatelyOnCommit() {
    let probe = LiveWriteProbe()
    let client = GeminiLiveClient(
      apiKey: "fixture-key", model: "gemini-transcribe-live-1", smartTranscription: true,
      vadMode: "hybrid", endpointAligned: true)
    client.connectTransport = { _, _ in }
    client.writeTransport = { _, text, completion in probe.accept(text, completion) }
    client.connect()
    client.recoveryReady()
    client.startNewTurn()

    // Speech and initial trailing pause both complete before commit.
    say(client)
    client.recoveryDrain()
    probe.finish(0)
    client.recoveryDrain()
    pause(client, milliseconds: 500)
    client.recoveryDrain()
    probe.finish(1)
    client.recoveryDrain()

    // A final trailing silence chunk stays in flight when commitTurn runs.
    pause(client, milliseconds: 200)
    client.recoveryDrain()
    XCTAssertEqual(probe.sent.count, 3)

    let done = expectation(description: "commit settles immediately on pre-terminal final")
    let lock = NSLock()
    var outcome: Outcome?
    client.commitTurn { value in
      lock.lock()
      XCTAssertNil(outcome, "a turn settles once")
      outcome = value
      lock.unlock()
      done.fulfill()
    }
    client.recoveryDrain()
    XCTAssertEqual(probe.sent.count, 3, "audioStreamEnd waits behind the silence write")

    // Final covering all spoken audio arrives before audioStreamEnd goes in flight.
    client.fixtureMessage([
      "inputTranscription": ["text": "All spoken words."], "turnComplete": true,
    ])

    // Unblock trailing silence and complete audioStreamEnd; must settle immediately without timeout.
    probe.finish(2)
    client.recoveryDrain()
    XCTAssertEqual(probe.sent.count, 4)
    XCTAssertTrue(probe.sent[3].contains("audioStreamEnd"))
    probe.finish(3)
    client.recoveryDrain()

    wait(for: [done], timeout: 0.5)
    XCTAssertEqual(text(lock.withLock { outcome }), "All spoken words.")
    XCTAssertEqual(client.lastSettlePath, "pre_release_final")
    client.shutdown()
  }

  func testStateFromOneTurnDoesNotCarryIntoTheNext() {
    let client = readyClient(LiveWriteProbe(), vadMode: "hybrid", smart: false)
    client.startNewTurn()
    say(client)
    pause(client)
    client.fixtureMessage(["inputTranscription": ["text": "Abandoned."], "turnComplete": true])
    client.abandonTurn()
    client.recoveryReady()
    client.startNewTurn()
    say(client)
    let commit = commit(client)
    XCTAssertNil(commit.outcome())
    client.fixtureMessage(["inputTranscription": ["text": "Second."], "turnComplete": true])
    wait(for: [commit.done], timeout: 2)
    XCTAssertEqual(text(commit.outcome()), "Second.")
    client.shutdown()
  }

  // MARK: SMART safety

  func testContextMismatchStillFailsTheTurnDuringTheHold() {
    let client = readyClient(LiveWriteProbe(), vadMode: "hybrid")
    client.startNewTurn()
    client.lock.lock()
    client.sessionCommittedTranscript = "Earlier turn."
    client.lock.unlock()
    say(client)
    pause(client)
    client.fixtureMessage(["inputTranscription": ["text": "Unrelated."], "turnComplete": true])
    XCTAssertTrue(lost("lost_context_mismatch"))
    XCTAssertFalse(client.canCommitTurn)
    let commit = commit(client)
    wait(for: [commit.done], timeout: 2)
    guard case .failure? = commit.outcome() else { return XCTFail("must fail closed") }
    client.shutdown()
  }

  func testAReplayOfEarlierTurnsDoesNotSettleThisOne() {
    let client = readyClient(LiveWriteProbe(), vadMode: "hybrid")
    client.startNewTurn()
    client.lock.lock()
    client.sessionCommittedTranscript = "Earlier turn."
    client.lock.unlock()
    say(client)
    pause(client)
    client.fixtureMessage(["inputTranscription": ["text": "Earlier turn."], "turnComplete": true])
    let commit = commit(client)
    XCTAssertNil(commit.outcome())
    client.fixtureMessage([
      "inputTranscription": ["text": "Earlier turn. New words."], "turnComplete": true,
    ])
    wait(for: [commit.done], timeout: 2)
    XCTAssertEqual(text(commit.outcome()), "New words.")
    client.shutdown()
  }

  func testDeleteEverythingBeforeTheReleaseSettlesEmpty() {
    let client = readyClient(LiveWriteProbe(), vadMode: "hybrid")
    client.startNewTurn()
    say(client)
    pause(client)
    client.fixtureMessage(["inputTranscription": ["text": "First draft."], "turnComplete": true])
    say(client)
    client.fixtureMessage(["interimInputTranscription": ["text": "Delete everything"]])
    pause(client)
    client.fixtureMessage(["inputTranscription": [:], "turnComplete": true])
    let commit = commit(client)
    XCTAssertEqual(text(commit.outcome()), "", "the edit emptied the text, so nothing is pasted")
    wait(for: [commit.done], timeout: 2)
    client.shutdown()
  }

  func testDeleteEverythingAfterTheReleaseSettlesEmpty() {
    let client = readyClient(LiveWriteProbe(), vadMode: "hybrid")
    client.startNewTurn()
    say(client)
    pause(client)
    client.fixtureMessage(["inputTranscription": ["text": "First draft."], "turnComplete": true])
    say(client)
    let commit = commit(client)
    client.fixtureMessage(["inputTranscription": [:], "turnComplete": true])
    wait(for: [commit.done], timeout: 2)
    XCTAssertEqual(text(commit.outcome()), "")
    client.shutdown()
  }

  func testSendAudioChunkUsesPrecomputedLevelsAndDropsDigitalZeroFloor() {
    let client = readyClient(LiveWriteProbe(), vadMode: "hybrid")
    client.startNewTurn()
    // Precomputed silent/floor levels must override loud PCM without rescanning it.
    let loudPCM = audio(milliseconds: 600, speech: true)
    client.sendAudioChunk(loudPCM, frameLevels: [-170.0, -180.0, -.infinity])
    client.fixtureMessage(["inputTranscription": ["text": "Earlier."], "turnComplete": true])
    // Trailing floor values after the final must not register as speech.
    client.sendAudioChunk(loudPCM, frameLevels: [-170.0, -200.0])
    let firstCommit = commit(client)
    wait(for: [firstCommit.done], timeout: 2)
    XCTAssertEqual(text(firstCommit.outcome()), "Earlier.")
    XCTAssertEqual(client.lastSettlePath, "pre_release_final")
    client.shutdown()

    // Non-floor precomputed levels must register as trailing speech even for silent PCM.
    let second = readyClient(LiveWriteProbe(), vadMode: "hybrid")
    second.startNewTurn()
    let silentPCM = Data(count: 600 * 32)
    second.sendAudioChunk(silentPCM, frameLevels: Array(repeating: -65.0, count: 40))
    second.fixtureMessage(["inputTranscription": ["text": "Earlier."], "turnComplete": true])
    second.sendAudioChunk(silentPCM, frameLevels: [-20.0, -20.0, -20.0])
    let secondCommit = commit(second)
    XCTAssertNil(secondCommit.outcome(), "precomputed speech levels wait for the final")
    second.fixtureMessage(["inputTranscription": ["text": "Earlier, more."], "turnComplete": true])
    wait(for: [secondCommit.done], timeout: 2)
    XCTAssertEqual(text(secondCommit.outcome()), "Earlier, more.")
    second.shutdown()
  }
}
