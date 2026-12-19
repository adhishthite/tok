// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

// The REST client is internal to TokEngine; see DirectRunner for why this tool reaches in.
@testable import TokEngine

/// Sends clip audio to GeminiRestClient alone, with no Live socket, so REST transcription models
/// compare on latency, tokens, and accuracy. The audio is built and encoded as the engine builds
/// the backup route's. Every clip runs on every arm back to back in a rotating order.
final class RestRunner: BackgroundRunner {
  private let options: HarnessOptions
  private let arms: [HarnessArm]
  private let configurations: [String: EngineConfiguration]
  private let clipDirectory: URL
  private let queue: ClipQueue
  private let log: HarnessRunLog

  /// The client's own 10 s request limit, its one rate-limit wait of up to 8 s, and the retry.
  private static let resultTimeout: TimeInterval = 35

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
    log = try HarnessRunLog(root: options.root, prefix: "rest")
  }

  func requestStop() { queue.stop() }

  func run() -> Int32 {
    let models = arms.map { "\($0.name)=\(configurations[$0.name]?.geminiModel ?? "-")" }
    log.report(
      "run \(log.runId): \(queue.count) clips x \(arms.count) arms (\(models.joined(separator: ", "))), \(options.workers) workers"
    )
    let group = DispatchGroup()
    for _ in 0..<options.workers {
      group.enter()
      Thread.detachNewThread { [self] in
        while let item = queue.next() { runItem(item) }
        group.leave()
      }
    }
    group.wait()
    log.close()
    log.report("finished: \(log.written) turns")
    return 0
  }

  private func runItem(_ item: ClipQueue.Item) {
    let url = clipDirectory.appendingPathComponent("\(item.clip.clipId).wav")
    guard let speech = try? DirectAudio.speech(url: url) else {
      log.report("[\(item.clip.clipId)] cannot read clip audio")
      return
    }
    var rng = SeededGenerator(seed: UInt64(item.index) &* 104_729 &+ 17)
    let lead = Double.random(in: 150...450, using: &rng)
    let offset = item.index % arms.count
    for arm in Array(arms[offset...] + arms[..<offset]) {
      guard let config = configurations[arm.name] else { continue }
      var turnRng = rng
      let audio = DirectAudio.turn(
        speech: speech, preRollMs: Double(config.preRollMs), leadMs: lead, tailMs: options.tailMs,
        using: &turnRng)
      let row = turn(
        arm: arm, config: config, item: item, pcm: DirectAudio.pcm16(audio.preRoll + audio.paced),
        leadMs: lead)
      log.write(row, total: queue.count * arms.count)
      if row.outcome != "success" {
        log.report(
          "[\(row.arm)] \(row.clipId) \(row.outcome ?? "-") \(row.failures.joined(separator: "; "))"
        )
      }
    }
  }

  private func turn(
    arm: HarnessArm, config: EngineConfiguration, item: ClipQueue.Item, pcm: Data, leadMs: Double
  ) -> HarnessTurnRow {
    var row = HarnessTurnRow(
      streaming: item, arm: arm, config: config, runId: log.runId, mode: "rest",
      model: config.geminiModel, leadMs: leadMs, tailMs: options.tailMs)
    let encodeStart = ProcessInfo.processInfo.systemUptime
    let audio = RestAudioEncoder.encode(pcm: pcm)
    row.encodeMs = (ProcessInfo.processInfo.systemUptime - encodeStart) * 1000

    let done = DispatchSemaphore(value: 0)
    let lock = NSLock()
    var result:
      Result<(text: String, latencyMs: Double, inputTokens: Int?, outputTokens: Int?), Error>?
    let started = ProcessInfo.processInfo.systemUptime
    var finished = started
    let request = GeminiRestClient.transcribe(
      audio: audio, apiKey: config.geminiApiKey, model: config.geminiModel,
      languageCodes: config.languageCodes, customVocabulary: config.recognitionVocabulary,
      smartTranscription: config.smartTranscription
    ) { outcome in
      lock.lock()
      result = outcome
      finished = ProcessInfo.processInfo.systemUptime
      lock.unlock()
      done.signal()
    }
    guard done.wait(timeout: .now() + Self.resultTimeout) == .success else {
      request.cancel()
      row.outcome = "timeout"
      return row
    }
    lock.lock()
    let outcome = result
    row.roundtripMs = (finished - started) * 1000
    lock.unlock()
    switch outcome {
    case .success(let payload):
      row.requestMs = payload.latencyMs
      row.applyUsage(input: payload.inputTokens, output: payload.outputTokens)
      row.applyTranscript(payload.text)
    case .failure(let error):
      row.outcome = "error"
      row.failures = [(error as NSError).localizedDescription]
    case nil:
      row.outcome = "timeout"
    }
    return row
  }
}
