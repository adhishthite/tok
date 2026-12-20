// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Levels of the audio one hybrid-VAD turn has sent, so the client can tell whether anything was
/// said after the service finalized its text. Owner guards with its lock.
struct LiveSpeechTracker {
  private static let frameSamples = PCMAnalyzer.frameSamples
  private static let quietDb = -50.0
  private static let roomMarginDb = 8.0
  private static let minSpeechFrames = 3
  private static let finalLatencyFrames = 15
  private var frames: [Double] = []
  var position: Int { frames.count }

  mutating func append(_ levels: [Double]) { frames.append(contentsOf: levels) }
  /// Level of each 20 ms frame in dBFS. Digital zeros (synthetic padding) are omitted.
  static func levels(pcm: Data) -> [Double] {
    pcm.withUnsafeBytes { raw in
      let count = raw.count / 2
      return stride(from: 0, to: count, by: frameSamples).compactMap { start in
        let end = min(count, start + frameSamples)
        var sumSquares = 0.0
        for index in start..<end {
          let sample = Int16(
            littleEndian: raw.loadUnaligned(fromByteOffset: index * 2, as: Int16.self))
          sumSquares += Double(sample) * Double(sample)
        }
        guard sumSquares > 0 else { return nil }
        return 20 * log10((sumSquares / Double(end - start)).squareRoot() / 32768)
      }
    }
  }
  func hasSpeech(after position: Int) -> Bool {
    let line = AudioCaptureEngine.quietThresholdDb(
      frames: frames, configuredDb: Self.quietDb, marginDb: Self.roomMarginDb)
    let recent = frames.dropFirst(max(0, position - Self.finalLatencyFrames))
    return recent.count(where: { $0 > line }) >= Self.minSpeechFrames
  }
}

/// Token counts reported by the Live API for one turn. Missing counts stay nil.
struct LiveTokenUsage: Equatable, Sendable { let inputTokens, outputTokens, totalTokens: Int? }

/// Converts session-cumulative (or shrinking, therefore per-turn) usageMetadata into per-turn
/// counts. Owner guards with its lock.
struct LiveUsageMeter {
  private struct Counter {
    var last = 0
    var baseline = 0
    var reported = false
    mutating func record(_ value: Int?, perTurn: inout Bool) {
      guard let value else { return }
      if value < last { perTurn = true }
      (last, reported) = (value, true)
    }
    func turnValue(perTurn: Bool) -> Int? {
      reported ? max(0, last - (perTurn ? 0 : baseline)) : nil
    }
  }
  private var input = Counter(), output = Counter(), total = Counter()
  private(set) var countsArePerTurn = false
  var turnUsage: LiveTokenUsage? {
    let usage = LiveTokenUsage(
      inputTokens: input.turnValue(perTurn: countsArePerTurn),
      outputTokens: output.turnValue(perTurn: countsArePerTurn),
      totalTokens: total.turnValue(perTurn: countsArePerTurn))
    return [usage.inputTokens, usage.outputTokens, usage.totalTokens].contains { ($0 ?? 0) > 0 }
      ? usage : nil
  }
  static func outputCount(in usage: [String: Any]) -> Int? {
    (usage["responseTokenCount"] as? Int) ?? (usage["candidatesTokenCount"] as? Int)
  }

  mutating func record(_ usage: [String: Any]) {
    input.record(usage["promptTokenCount"] as? Int, perTurn: &countsArePerTurn)
    output.record(Self.outputCount(in: usage), perTurn: &countsArePerTurn)
    total.record(usage["totalTokenCount"] as? Int, perTurn: &countsArePerTurn)
  }

  mutating func record(_ usage: LiveUsageMetadata) {
    input.record(usage.promptTokenCount, perTurn: &countsArePerTurn)
    output.record(usage.outputCount, perTurn: &countsArePerTurn)
    total.record(usage.totalTokenCount, perTurn: &countsArePerTurn)
  }

  mutating func startTurn() {
    for counter in [\Self.input, \Self.output, \Self.total] {
      if countsArePerTurn { self[keyPath: counter].last = 0 }
      self[keyPath: counter].baseline = self[keyPath: counter].last
      self[keyPath: counter].reported = false
    }
  }

  mutating func startSession() { (input, output, total) = (Counter(), Counter(), Counter()) }
}

// Read fields independently. Bad optional fields must not invalidate the rest of a frame.
private struct Field: CodingKey, ExpressibleByStringLiteral {
  let stringValue: String
  var intValue: Int? { nil }
  init?(intValue: Int) { nil }
  init(stringValue: String) { self.stringValue = stringValue }
  init(stringLiteral value: String) { stringValue = value }
}
extension KeyedDecodingContainer where Key == Field {
  fileprivate func value<T: Decodable>(_ key: Field) -> T? {
    try? decodeIfPresent(T.self, forKey: key)
  }
  /// Present with any value but JSON null, which proto3 JSON treats as an unset field.
  fileprivate func isSet(_ key: Field) -> Bool {
    contains(key) && (try? decodeNil(forKey: key)) != true
  }
  // An explicit false or null suppresses a completion marker. Any other present value sets it.
  fileprivate func flag(_ key: Field) -> Bool { isSet(key) && value(key) != false }
}

struct LiveServerMessage: Decodable {
  let error: LiveServerError?
  let usageMetadata: LiveUsageMetadata?
  let hasSetupComplete, hasGoAway: Bool
  let serverContent: LiveServerContent?
  init(from decoder: Decoder) throws {
    let fields = try decoder.container(keyedBy: Field.self)
    error = fields.value("error")
    usageMetadata = fields.value("usageMetadata")
    hasSetupComplete = fields.isSet("setupComplete")
    hasGoAway = fields.isSet("goAway")
    serverContent = fields.value("serverContent")
  }
}

struct LiveServerError: Decodable {
  let code: Int?
  let status: String?
  let message: String
  init(from decoder: Decoder) throws {
    let fields = try decoder.container(keyedBy: Field.self)
    code = fields.value("code")
    status = fields.value("status")
    message = fields.value("message") ?? "Unknown server error"
  }
  /// The service, not the key or the setup, is at fault. Outranks any wording in `message`.
  var isTransient: Bool {
    if let code, [408, 429].contains(code) || (500...599).contains(code) { return true }
    return ["UNAVAILABLE", "INTERNAL", "RESOURCE_EXHAUSTED", "DEADLINE_EXCEEDED"].contains(status)
  }
  var category: String {
    isTransient ? "transient" : GeminiLiveClient.closeReasonCategory(message)
  }
}

struct LiveUsageMetadata: Decodable {
  let keys: [String]
  let promptTokenCount, responseTokenCount, candidatesTokenCount, totalTokenCount: Int?
  var outputCount: Int? { responseTokenCount ?? candidatesTokenCount }
  init(from decoder: Decoder) throws {
    let fields = try decoder.container(keyedBy: Field.self)
    keys = fields.allKeys.map(\.stringValue).sorted()
    promptTokenCount = fields.value("promptTokenCount")
    responseTokenCount = fields.value("responseTokenCount")
    candidatesTokenCount = fields.value("candidatesTokenCount")
    totalTokenCount = fields.value("totalTokenCount")
  }
}

struct LiveTextField: Decodable {
  let text: String?
  init(from decoder: Decoder) throws {
    text = try decoder.container(keyedBy: Field.self).value("text")
  }
  var nonWhitespace: (raw: String, trimmed: String)? {
    guard let text else { return nil }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : (text, trimmed)
  }
}

struct LiveModelTurn: Decodable {
  let parts: [LiveTextField]
  init(from decoder: Decoder) throws {
    let fields = try decoder.container(keyedBy: Field.self)
    var decoded: [LiveTextField] = []
    if var list = try? fields.nestedUnkeyedContainer(forKey: "parts") {
      while !list.isAtEnd {
        if let part = try? list.decode(LiveTextField.self) {
          decoded.append(part)
        } else {
          _ = try list.superDecoder()
        }
      }
    }
    parts = decoded
  }
}

struct LiveServerContent: Decodable {
  let inputTranscription, interimInputTranscription, inputAudioTranscription: LiveTextField?
  let modelTurn: LiveModelTurn?
  let outputTranscription: LiveTextField?
  let turnComplete, generationComplete: Bool
  init(from decoder: Decoder) throws {
    let fields = try decoder.container(keyedBy: Field.self)
    inputTranscription = fields.value("inputTranscription")
    interimInputTranscription = fields.value("interimInputTranscription")
    inputAudioTranscription = fields.value("inputAudioTranscription")
    modelTurn = fields.value("modelTurn")
    outputTranscription = fields.value("outputTranscription")
    turnComplete = fields.flag("turnComplete")
    generationComplete = fields.flag("generationComplete")
  }
}
