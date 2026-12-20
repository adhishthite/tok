// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

// The analyzer's stages are internal to TokEngine; see DirectRunner for why this tool reaches in.
@testable import TokEngine

/// Measures VocabularyAnalyzer on a fixture history: local preparation time and, unless the run is
/// offline, request latency, schema validity, suggestion counts, and tokens. It uses catalog
/// defaults, not the owner's settings or vocabulary, so a fixture gives the same prompt anywhere.
final class AnalyzerRunner: BackgroundRunner {
  private struct Usage {
    let input: Int?
    let output: Int?
    let thinking: Int?
  }

  private let options: HarnessOptions
  private let owner: [String: String]
  private let environmentPath: String?
  private let arms: [HarnessArm]
  private let configurations: [String: EngineConfiguration]
  private let log: HarnessRunLog
  private let session = PostProcessingRedirectPolicy.makeSession(resourceTimeout: 45)
  private let stopLock = NSLock()
  private var stopped = false

  /// Wide enough for any fixture the analyzer accepts.
  private static let days = 365

  init(
    options: HarnessOptions, apiKey: String, buildId: String,
    owner: [String: String] = HarnessSettings.ownerValues(),
    environmentPath: String? = ProcessInfo.processInfo.environment["HISTORY_DB"]
  ) throws {
    if HarnessSettings.isAppHistory(
      options.historyDB, owner: owner, environmentPath: environmentPath)
    {
      throw HarnessError.setup("--history-db is this Mac's own dictation history. Use a fixture.")
    }
    self.options = options
    self.owner = owner
    self.environmentPath = environmentPath
    arms = options.arms.compactMap(HarnessArm.named)
    configurations = HarnessSettings.configurations(
      arms: arms, owner: [:], apiKey: apiKey, buildId: buildId, vocabulary: nil)
    log = try HarnessRunLog(root: options.root, prefix: "analyze")
  }

  func requestStop() {
    stopLock.lock()
    stopped = true
    stopLock.unlock()
  }

  private var shouldStop: Bool {
    stopLock.lock()
    defer { stopLock.unlock() }
    return stopped
  }

  func run() -> Int32 {
    let models = arms.map { name in
      "\(name.name)=\(configurations[name.name].map(VocabularyAnalyzer.analysisModel) ?? "-")"
    }
    log.report(
      "run \(log.runId): \(options.repeats) rounds x \(arms.count) arms (\(models.joined(separator: ", "))), \(options.offline ? "offline" : "live")"
    )
    defer { log.close() }
    for round in 0..<options.repeats {
      let offset = round % arms.count
      for arm in Array(arms[offset...] + arms[..<offset]) {
        guard !shouldStop, let config = configurations[arm.name] else { continue }
        do {
          let row = try analyze(arm: arm, config: config, round: round)
          log.write(row, total: options.repeats * arms.count)
          report(row)
        } catch {
          log.report("Cannot analyze this history: \(error.localizedDescription)")
          return 66
        }
      }
    }
    log.report("finished: \(log.written) analyses")
    return 0
  }

  private func analyze(arm: HarnessArm, config: EngineConfiguration, round: Int) throws
    -> AnalyzerRow
  {
    if HarnessSettings.isAppHistory(
      options.historyDB, owner: owner, environmentPath: environmentPath)
    {
      throw HarnessError.setup("--history-db is this Mac's own dictation history. Use a fixture.")
    }
    let model = VocabularyAnalyzer.analysisModel(config)
    let started = ProcessInfo.processInfo.systemUptime
    let (rows, observed) = try VocabularyAnalyzer.loadHistory(
      dbPath: options.historyDB, days: Self.days)
    guard rows.count >= 5 else { throw VocabularyAnalysisError.insufficientHistory }
    let prompt = VocabularyAnalyzer.buildPrompt(
      rows: rows, pairs: VocabularyAnalyzer.findRetryPairs(rows), observed: observed, config: config
    )
    let request = try VocabularyAnalyzer.makeRequest(prompt: prompt, model: model, config: config)
    var row = AnalyzerRow(
      runId: log.runId, startedAt: ISO8601DateFormatter().string(from: Date()), arm: arm.name,
      round: round, model: model, historyRows: rows.count, observedCorrections: observed.count,
      promptChars: prompt.count,
      prepareMs: (ProcessInfo.processInfo.systemUptime - started) * 1000)
    if !options.offline { send(request, into: &row) }
    return row
  }

  private func send(_ request: URLRequest, into row: inout AnalyzerRow) {
    let done = DispatchSemaphore(value: 0)
    var received: (data: Data?, response: URLResponse?, error: Error?)
    let started = ProcessInfo.processInfo.systemUptime
    session.dataTask(with: request) { data, response, error in
      received = (data, response, error)
      done.signal()
    }.resume()
    // The session's 45 s resource limit always ends the task.
    done.wait()
    row.roundtripMs = (ProcessInfo.processInfo.systemUptime - started) * 1000
    if let error = received.error {
      row.outcome = "error"
      row.failures = [error.localizedDescription]
      return
    }
    let status = (received.response as? HTTPURLResponse)?.statusCode ?? 0
    row.httpStatus = status
    guard (200...299).contains(status), let data = received.data else {
      row.outcome = "http_error"
      return
    }
    let usage = Self.usage(in: data)
    row.inputTokens = usage.input
    row.outputTokens = usage.output
    row.thinkingTokens = usage.thinking
    row.tokensMetered = usage.input != nil && usage.output != nil
    guard let raw = try? VocabularyAnalyzer.decodeResponse(data) else {
      row.outcome = "invalid_response"
      row.schemaValid = false
      return
    }
    row.outcome = "success"
    row.schemaValid =
      Self.matches(raw["vocabulary"], fields: ["term", "reason"], limit: 15)
      && Self.matches(raw["replacements"], fields: ["wrong", "right", "reason"], limit: 10)
    row.vocabularyCount = (raw["vocabulary"] as? [Any])?.count
    row.replacementCount = (raw["replacements"] as? [Any])?.count
    row.acceptedCount = VocabularyAnalyzer.parseSuggestions(raw: raw, known: []).count
  }

  private static func usage(in data: Data) -> Usage {
    let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    let usage = json?["usageMetadata"] as? [String: Any]
    return Usage(
      input: usage?["promptTokenCount"] as? Int, output: usage?["candidatesTokenCount"] as? Int,
      thinking: usage?["thoughtsTokenCount"] as? Int)
  }

  /// The array the request's schema asks for: within its limit, every required field a string.
  private static func matches(_ value: Any?, fields: [String], limit: Int) -> Bool {
    guard let entries = value as? [[String: Any]], entries.count <= limit else { return false }
    return entries.allSatisfy { entry in fields.allSatisfy { entry[$0] is String } }
  }

  private func report(_ row: AnalyzerRow) {
    let number = { (value: Int?) in value.map(String.init) ?? "-" }
    log.report(
      "[\(row.arm)] \(row.outcome) rows=\(row.historyRows) "
        + String(format: "prepare=%.1fms ", row.prepareMs)
        + "request=\(row.roundtripMs.map { String(format: "%.0fms", $0) } ?? "-") "
        + "schema=\(row.schemaValid.map(String.init) ?? "-") accepted=\(number(row.acceptedCount)) "
        + "tokens=\(number(row.inputTokens))/\(number(row.outputTokens)) "
        + row.failures.joined(separator: "; "))
  }
}
