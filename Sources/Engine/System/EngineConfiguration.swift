// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

public struct EngineConfiguration: Sendable {
  public init() {}
  public var geminiApiKey: String = ""
  public var geminiModel: String = ModelCatalog.recommendedRESTModel
  public var geminiLiveModel: String = ModelCatalog.recommendedLiveModel
  public var (smartTranscription, postProcessEnabled) = (true, false)
  public var postProcessAppContext = false
  public var postProcessModel = ModelCatalog.defaultCleanupModel
  public var postProcessTimeoutMs = 2500
  public var (postProcessInputPricePer1M, postProcessOutputPricePer1M) = (1.50, 7.50)
  // Region-qualified BCP-47 codes matching the live-transcribe language table.
  public var languageCodes: [String] = ["en-IN", "hi-IN", "mr-IN"]
  public var customVocabulary: [String] = []
  /// The service accepts at most this many vocabulary terms per request.
  public static let vocabularyLimit = 1000
  /// The documented sweet spot; more terms dilute the bias.
  public static let vocabularyRecommended = 100
  /// The terms sent with recognition requests: the first `vocabularyLimit` entries.
  public var recognitionVocabulary: [String] {
    Array(customVocabulary.prefix(Self.vocabularyLimit))
  }
  /// Terms beyond the limit that recognition requests leave out.
  public var customVocabularyDropped: Int { max(0, customVocabulary.count - Self.vocabularyLimit) }
  public var customVocabularyFile: String = "vocabulary.txt"
  var replacementRules: [ReplacementRule] = []
  var compiledReplacementRules: [ReplacementEngine.CompiledRule] = []
  public var (hotkey, hotkeyMode) = ("fn", "push_to_talk")
  public var shortcutLabel: String {
    hotkey == "fn" ? "Fn" : hotkey.replacingOccurrences(of: "_", with: " ").capitalized
  }
  public var (holdToLockSec, lockLimitSec) = (15.0, 120.0)
  public var (soundFeedback, releaseSound) = (false, false)
  public var (showHUD, hudFollowFocus, hudRevealStyle, hudParticles) = (true, true, "drift", false)
  public var privacyMode = false
  public var (duckAudio, duckFraction) = (false, 0.2)
  public var (enableLiveWebSocket, restFallbackTimeout) = (true, 4.0)
  public var (preRollMs, inputDevice) = (400, "")
  public var (postRollMs, postRollMaxMs, postRollMinMs) = (250, 1500, 30)
  public var (quietMarginDb, trailSilenceDb) = (8.0, -40.0)
  public var (vadMode, vadSilenceMs) = ("manual", 1500)
  public var (wsEndpointAligned, chunkMs, silenceFlushMs) = (true, 100, 200)
  public var (keepMicrophoneWarm, micWarmHoldSeconds, micIdleTimeoutSec) = (false, 0, 300)
  public var (liveInputPricePer1M, liveOutputPricePer1M) = (2.50, 15.00)
  public var (restInputPricePer1M, restOutputPricePer1M) = (1.25, 7.50)
  // Append the space to the delivered payload only.
  public var (restoreClipboard, trailingSpace, axInjectionEnabled) = (true, true, false)
  public var logLevel = "normal"
  public var (historyEnabled, historyRetentionDays) = (true, 0)
  public var shareUsageMetrics = false
  public var historyDbPath = ""
  public var (statsEnabled, statsWordsEnabled, typingWordsPerMinute) = (true, true, 40)
  // Assigned by SettingsStore from the bundle revision; never a user preference.
  public var buildId: String = ""
  public var analyzeModel: String = ModelCatalog.defaultAnalyzeModel
  public var (analyzeContext, learnCorrections, learnDelayMs) = ("", false, 8000)
  // nil when unset so new rows match legacy NULL rows; trimmed and capped to 64 chars.
  public var experimentTag: String? = nil
  static func parseVocabulary(from text: String) -> [String] {
    func trim(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
    let trimmed = trim(text)
    if trimmed.hasPrefix("["), trimmed.hasSuffix("]"),
      let array = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) as? [String]
    {
      return array.map(trim).filter { !$0.isEmpty }
    }
    func content(_ s: String) -> Bool { !s.isEmpty && !s.hasPrefix("#") }
    return text.components(separatedBy: .newlines).map(trim).filter(content)
      .flatMap { $0.components(separatedBy: ",") }.map(trim).filter(content)
  }
  static func parseContextDirective(from text: String) -> String {
    text.components(separatedBy: .newlines).compactMap { line -> String? in
      let cleaned = line.trimmingCharacters(in: .whitespacesAndNewlines)
      let lower = cleaned.lowercased()
      guard lower.hasPrefix("# context:") || lower.hasPrefix("#context:"),
        let colon = cleaned.firstIndex(of: ":")
      else { return nil }
      let value = cleaned[cleaned.index(after: colon)...].trimmingCharacters(in: .whitespaces)
      return value.isEmpty ? nil : value
    }.joined(separator: " ")
  }
  static func splitVocabularyItems(_ items: [String]) -> (vocab: [String], rules: [ReplacementRule])
  {
    var vocab: [String] = []
    var rules: [ReplacementRule] = []
    var seenWrong = Set<String>()
    for item in items {
      guard let arrow = item.range(of: "=>") else {
        vocab.append(item)
        continue
      }
      let wrong = item[item.startIndex..<arrow.lowerBound].trimmingCharacters(
        in: .whitespacesAndNewlines)
      let right = item[arrow.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
      if wrong.isEmpty || right.isEmpty { continue }
      guard seenWrong.insert(wrong.lowercased()).inserted else { continue }
      rules.append(ReplacementRule(wrong: wrong, right: right))
    }
    return (vocab, rules)
  }
  // Canonical BCP-47 casing: language lowercase, script Titlecase, region UPPERCASE.
  static func normalizeLanguageCode(_ raw: String) -> String {
    let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "-")
    return parts.enumerated().map { idx, part in
      let s = String(part)
      if idx == 0 { return s.lowercased() }
      if s.count == 4 { return s.prefix(1).uppercased() + s.dropFirst().lowercased() }
      return s.uppercased()
    }.joined(separator: "-")
  }
  static func parseLanguages(_ value: String, fallback: [String]) -> [String] {
    let languages = value.components(separatedBy: ",").map(normalizeLanguageCode).filter {
      !$0.isEmpty
    }
    if languages.contains("auto") || languages.contains("all") { return [] }
    return languages.isEmpty ? fallback : languages
  }
  public static func load(values: [String: String], vocabularyText: String? = nil)
    -> EngineConfiguration
  {
    var config = EngineConfiguration()
    config.geminiApiKey = values["GEMINI_API_KEY"] ?? ""
    for setting in SettingCatalog.all {
      setting.apply(&config, values[setting.key] ?? setting.defaultValue)
    }
    var items = config.customVocabulary
    if let vocabularyText {
      items.append(contentsOf: parseVocabulary(from: vocabularyText))
      if config.analyzeContext.isEmpty {
        config.analyzeContext = parseContextDirective(from: vocabularyText)
      }
    }
    let split = splitVocabularyItems(items)
    config.replacementRules = split.rules
    config.compiledReplacementRules = ReplacementEngine.compile(split.rules)
    var seen = Set<String>()
    config.customVocabulary = (split.vocab + split.rules.map(\.right)).compactMap { value in
      let term = value.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !term.isEmpty, seen.insert(term.lowercased()).inserted else { return nil }
      return term
    }
    Log.isVerbose = config.logLevel == "verbose"
    return config
  }
}
