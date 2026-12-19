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
import XCTest

@testable import TokEngine

extension GeminiLiveClient {
  func recoveryFixture(_ probe: LiveWriteProbe) {
    webSocketTask = urlSession.webSocketTask(with: URL(string: "wss://example.invalid")!)
    writeTransport = { _, text, completion in probe.accept(text, completion) }
  }
  func recoveryReady() {
    let data = try! JSONSerialization.data(withJSONObject: ["setupComplete": [:]])
    handleIncomingMessage(.data(data), epoch: connectionID)
    recoveryDrain()
  }
  func recoveryDrain() {
    sendQueue.sync {}
    sendQueue.sync {}
  }
  var recoveryPending: Int {
    lock.lock()
    defer { lock.unlock() }
    return pendingWrites.count
  }
  var recoveryGap: Bool {
    lock.lock()
    defer { lock.unlock() }
    return turnHasAudioGap
  }
  func recoveryExpire() {
    lock.lock()
    let work = writeDeadline
    lock.unlock()
    work?.perform()
    recoveryDrain()
  }
  func recoveryConnectionFailure() {
    connectionFailed(epoch: connectionID, error: NSError(domain: "fixture", code: 2))
    recoveryDrain()
  }
  func recoverySend(_ text: String) {
    sendTurnMessage(text)
    recoveryDrain()
  }
}
extension GeminiLiveClient {
  func recoveryForceSettleAge() {
    lock.lock()
    turnCommitTime = ProcessInfo.processInfo.systemUptime - 10
    commitWritesCompletedAt = turnCommitTime
    let current = turnID
    lock.unlock()
    attemptSettle(turn: current)
  }
}
extension GeminiLiveClient {
  func fixtureOpen() {
    lock.lock()
    turnID &+= 1
    turnOpen = true
    readyState = true
    turnHasAudioGap = false
    hasFiredTurnCompletion = false
    currentTurnText = ""
    committedTranscript = ""
    interimTranscript = ""
    turnLastCumulativeServerFinal = nil
    lock.unlock()
  }
  func fixtureMessage(_ fields: [String: Any], oldConnection: Bool = false) {
    let bytes = try! JSONSerialization.data(withJSONObject: ["serverContent": fields])
    lock.lock()
    let epoch = connectionID
    lock.unlock()
    handleIncomingMessage(.data(bytes), epoch: oldConnection ? epoch &- 1 : epoch)
  }
  func fixtureCompletion(
    _ completion:
      @escaping (Result<(text: String, firstTokenMs: Double, totalMs: Double), Error>) -> Void
  ) {
    lock.lock()
    isCommitting = true
    turnCommitTime = ProcessInfo.processInfo.systemUptime
    commitWritesComplete = true
    commitWritesCompletedAt = turnCommitTime
    turnCompletion = completion
    lock.unlock()
  }
  func fixtureMeteredUsage() {
    lock.lock()
    usageMeter.record(["promptTokenCount": 20, "responseTokenCount": 3])
    lock.unlock()
  }
  func fixtureSetupComplete() {
    let bytes = try! JSONSerialization.data(withJSONObject: ["setupComplete": [:]])
    handleIncomingMessage(.data(bytes), epoch: connectionID)
  }
  func fixtureIdleRotation() { connect(onlyWhenIdle: true, expectedConnection: connectionID) }
  func fixtureText() -> String {
    lock.lock()
    defer { lock.unlock() }
    return currentTurnText
  }
  func fixtureGap() {
    lock.lock()
    turnHasAudioGap = true
    lock.unlock()
  }
  func fixtureBeginCommit(
    _ completion:
      @escaping (Result<(text: String, firstTokenMs: Double, totalMs: Double), Error>) -> Void
  ) {
    beginCommit(turn: turnID, completion: completion)
  }
}

extension GeminiLiveClient {
  /// Feeds a top-level usageMetadata message, the shape every live server message can carry.
  func fixtureUsage(prompt: Int?, response: Int?, responseKey: String = "responseTokenCount") {
    var usage: [String: Any] = [:]
    if let prompt { usage["promptTokenCount"] = prompt }
    if let response { usage[responseKey] = response }
    let bytes = try! JSONSerialization.data(withJSONObject: ["usageMetadata": usage])
    handleIncomingMessage(.data(bytes), epoch: connectionID)
  }
  /// Whether the check that parks an idle session is armed for the current connection.
  var fixtureIdleParkArmed: Bool {
    lock.lock()
    defer { lock.unlock() }
    return idleParkWorkItem != nil
  }
}

extension GeminiLiveClient {
  /// Keeps every connect off the network and answers writes at once.
  func fixtureOffline() {
    connectTransport = { _, _ in }
    writeTransport = { _, _, completion in completion(nil) }
  }
  var fixtureConnectionID: UInt64 {
    lock.lock()
    defer { lock.unlock() }
    return connectionID
  }
  /// The service closes the current socket with a close frame, then the receive call fails.
  func fixtureServerClose(code: URLSessionWebSocketTask.CloseCode, reason: String) {
    guard let task = webSocketTask else { return XCTFail("no socket to close") }
    urlSession(urlSession, webSocketTask: task, didCloseWith: code, reason: Data(reason.utf8))
    connectionFailed(epoch: fixtureConnectionID, error: NSError(domain: "fixture", code: 57))
  }
  /// A raw top-level server message on a given connection.
  func fixtureServerMessage(_ message: [String: Any], epoch: UInt64? = nil) {
    let bytes = try! JSONSerialization.data(withJSONObject: message)
    handleIncomingMessage(.data(bytes), epoch: epoch ?? fixtureConnectionID)
  }
  /// Runs the write queue until chained writes and the commit behind them have settled.
  func fixtureDrainWrites() {
    for _ in 0..<40 { sendQueue.sync {} }
  }
}
