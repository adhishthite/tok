// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

// The Live client is internal to TokEngine. This Debug-only tool reaches it the same way
// LiveIntegrationTests does, instead of widening the engine's public API for measurement.
@testable import TokEngine

/// Streams clip audio straight into GeminiLiveClient, bypassing speakers and microphone,
/// so many turns run at once. Measures what happens after capture: the end signal,
/// commit-to-result round trip, and transcript accuracy by accent and language. It says
/// nothing about capture start or the capture tail; the acoustic runner covers those.
///
/// Each worker holds one persistent socket per arm, as the app holds one, and runs every
/// clip on every arm back to back in a rotating order, so network contention falls on
/// all arms alike. Audio is paced in real time, chunk by chunk, like the capture engine.
final class DirectRunner: BackgroundRunner {
  private let options: HarnessOptions
  private let arms: [HarnessArm]
  private let configurations: [String: EngineConfiguration]
  private let clipDirectory: URL
  private let queue: ClipQueue
  private let log: HarnessRunLog

  private static let readyTimeout: TimeInterval = 20
  private static let resultTimeout: TimeInterval = 20

  init(
    options: HarnessOptions, clips: [HarnessClip], owner: [String: String], apiKey: String,
    vocabulary: String?, buildId: String
  ) throws {
    self.options = options
    arms = options.arms.compactMap(HarnessArm.named)
    configurations = HarnessSettings.configurations(
      arms: arms, owner: owner, apiKey: apiKey, buildId: buildId, vocabulary: vocabulary)
    clipDirectory = options.root.appendingPathComponent("build/harness/clips")
    queue = ClipQueue(clips: clips, repeats: options.repeats, seed: options.seed)
    log = try HarnessRunLog(root: options.root, prefix: "direct")
  }

  func requestStop() { queue.stop() }

  func run() -> Int32 {
    log.report(
      "run \(log.runId): \(queue.count) clips x \(arms.count) arms (\(arms.map(\.name).joined(separator: ", "))), \(options.workers) workers"
    )
    let group = DispatchGroup()
    for worker in 0..<options.workers {
      group.enter()
      Thread.detachNewThread { [self] in
        work(worker: worker)
        group.leave()
      }
    }
    group.wait()
    log.close()
    log.report("finished: \(log.written) turns")
    return 0
  }

  // MARK: - Worker

  private func work(worker: Int) {
    var clients: [String: GeminiLiveClient] = [:]
    var usages: [String: TrailingUsage] = [:]
    for arm in arms {
      guard let config = configurations[arm.name] else { continue }
      let client = GeminiLiveClient(
        apiKey: config.geminiApiKey, model: config.geminiLiveModel,
        smartTranscription: config.smartTranscription, languageCodes: config.languageCodes,
        customVocabulary: config.recognitionVocabulary, vadMode: config.vadMode,
        vadSilenceMs: config.vadSilenceMs, endpointAligned: config.wsEndpointAligned)
      let usage = TrailingUsage()
      client.onTrailingUsageUpdate = { usage.record(turn: $0, input: $1, output: $2) }
      usages[arm.name] = usage
      client.connect(reason: "startup")
      clients[arm.name] = client
    }
    defer { for client in clients.values { client.shutdown() } }
    var rng = SeededGenerator(seed: options.seed &+ UInt64(worker) &* 7919)
    while let item = queue.next() {
      guard let speech = try? DirectAudio.speech(url: url(for: item.clip)) else {
        log.report("[\(item.clip.clipId)] cannot read clip audio")
        continue
      }
      let lead = Double.random(in: 150...450, using: &rng)
      let offset = item.index % arms.count
      for arm in Array(arms[offset...] + arms[..<offset]) {
        guard let client = clients[arm.name], let usage = usages[arm.name],
          let config = configurations[arm.name]
        else { continue }
        var turnRng = SeededGenerator(seed: UInt64(item.index) &* 104_729 &+ 17)
        let row = turn(
          client: client, usage: usage, config: config, arm: arm, item: item, speech: speech,
          leadMs: lead, rng: &turnRng)
        log.write(row, total: queue.count * arms.count)
        if row.outcome != "success" {
          log.report(
            "[\(row.arm)] \(row.clipId) \(row.outcome ?? "-") \(row.failures.joined(separator: "; "))"
          )
        }
      }
    }
  }

  private func url(for clip: HarnessClip) -> URL {
    clipDirectory.appendingPathComponent("\(clip.clipId).wav")
  }

  private func turn(
    client: GeminiLiveClient, usage: TrailingUsage, config: EngineConfiguration, arm: HarnessArm,
    item: ClipQueue.Item, speech: [Float], leadMs: Double, rng: inout SeededGenerator
  ) -> HarnessTurnRow {
    var row = HarnessTurnRow(
      streaming: item, arm: arm, config: config, runId: log.runId, mode: "direct",
      model: config.geminiLiveModel, leadMs: leadMs, tailMs: options.tailMs)
    row.vadMode = config.vadMode

    let readyBy = ProcessInfo.processInfo.systemUptime + Self.readyTimeout
    // Only a client with no socket at all needs a connect here. One that is mid-handshake
    // (a post-turn session reset) is already on its way to ready, and connecting again would
    // cancel that handshake and open a second socket. A reconnect still waiting out its backoff
    // has no socket, so connecting here only replaces the wait.
    if ["closed", "parked"].contains(client.socketStateAtKeydown.state) {
      client.connect(onlyWhenIdle: true, reason: "reconnect")
    }
    while !client.isReady, ProcessInfo.processInfo.systemUptime < readyBy {
      Thread.sleep(forTimeInterval: 0.05)
    }
    guard client.isReady else {
      row.outcome = "not_ready"
      row.socketStateAtKeydown = client.socketStateAtKeydown.state
      return row
    }
    row.socketStateAtKeydown = client.socketStateAtKeydown.state

    let (preRoll, paced) = DirectAudio.turn(
      speech: speech, preRollMs: Double(config.preRollMs), leadMs: leadMs, tailMs: options.tailMs,
      using: &rng)
    let token = UUID()
    client.startNewTurn(token: token)
    client.sendAudioChunk(DirectAudio.pcm16(preRoll))
    let chunk = max(1, Int(Double(config.chunkMs) * DirectAudio.sampleRate / 1000))
    let started = ProcessInfo.processInfo.systemUptime
    var position = 0
    while position < paced.count {
      let end = min(paced.count, position + chunk)
      let due = Double(end) / DirectAudio.sampleRate
      let wait = due - (ProcessInfo.processInfo.systemUptime - started)
      if wait > 0 { Thread.sleep(forTimeInterval: wait) }
      client.sendAudioChunk(DirectAudio.pcm16(Array(paced[position..<end])))
      position = end
    }
    // The synthetic silence flush is digital zeros, as AudioCaptureEngine appends.
    // With a zero flush the capture engine appends nothing, so nothing is sent.
    if config.silenceFlushMs > 0 { client.sendAudioChunk(Data(count: config.silenceFlushMs * 32)) }
    guard client.canCommitTurn else {
      client.abandonTurn()
      row.outcome = "not_committable"
      return row
    }

    let done = DispatchSemaphore(value: 0)
    let resultLock = NSLock()
    var result: Result<(text: String, firstTokenMs: Double, totalMs: Double), Error>?
    let commitAt = ProcessInfo.processInfo.systemUptime
    var settledAt = commitAt
    client.commitTurn { outcome in
      resultLock.lock()
      result = outcome
      settledAt = ProcessInfo.processInfo.systemUptime
      resultLock.unlock()
      done.signal()
    }
    guard done.wait(timeout: .now() + Self.resultTimeout) == .success else {
      client.abandonTurn()
      row.outcome = "timeout"
      return row
    }
    resultLock.lock()
    let outcome = result
    let roundtrip = (settledAt - commitAt) * 1000
    resultLock.unlock()
    row.settlePath = client.lastSettlePath
    let split = client.lastRoundTrip
    row.commitToFinalMs = split.finalMs
    row.commitToTurnCompleteMs = split.turnCompleteMs
    switch outcome {
    case .success(let payload):
      row.roundtripMs = roundtrip
      row.applyTranscript(payload.text)
      // The service can report usage after the transcript, so an unmetered turn waits out the
      // window in which the replaced socket still listens for it.
      let settled = client.lastTurnUsage
      let late =
        settled?.inputTokens != nil && settled?.outputTokens != nil
        ? nil : usage.wait(for: token, timeout: GeminiLiveClient.retiredUsageGraceSeconds)
      row.applyUsage(
        input: late?.input ?? settled?.inputTokens, output: late?.output ?? settled?.outputTokens)
    case .failure(let error):
      row.outcome = "error"
      row.roundtripMs = roundtrip
      row.hypothesis = nil
      row.failures = [(error as NSError).localizedDescription]
    case nil:
      row.outcome = "timeout"
    }
    return row
  }
}
