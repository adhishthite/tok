// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

public enum SettingGroup: String, CaseIterable, Identifiable, Sendable {
  case general = "General"
  case transcription = "Transcription"
  case audio = "Audio"
  case appearance = "Appearance"
  case vocabulary = "Vocabulary"
  case privacy = "Privacy"
  case advanced = "Advanced"
  case about = "About"
  public var id: String { rawValue }
  public var symbol: String {
    switch self {
    case .general: "gearshape"
    case .transcription: "text.bubble"
    case .audio: "mic"
    case .appearance: "circle.lefthalf.filled"
    case .vocabulary: "character.book.closed"
    case .privacy: "lock.shield"
    case .advanced: "slider.horizontal.3"
    case .about: "info.circle"
    }
  }
}

public enum SettingKind: Sendable {
  case toggle
  case text
  case microphone
  case integer(ClosedRange<Int>)
  case decimal(ClosedRange<Double>)
  case choice([String])
}

public enum SettingUnit: Sendable {
  case seconds
  case milliseconds
  case days
  case decibels
  case usdPerMillionTokens
  case wordsPerMinute
  public var label: String {
    switch self {
    case .seconds: "s"
    case .milliseconds: "ms"
    case .days: "days"
    case .decibels: "dBFS"
    case .usdPerMillionTokens: "USD"
    case .wordsPerMinute: "wpm"
    }
  }
  public var fractionDigits: ClosedRange<Int> {
    switch self {
    case .seconds, .decibels: 0...1
    case .milliseconds, .days, .wordsPerMinute: 0...0
    case .usdPerMillionTokens: 2...2
    }
  }
}

public struct SettingCondition: Sendable {
  private let evaluate: @Sendable ((String) -> String) -> Bool
  private init(_ evaluate: @escaping @Sendable ((String) -> String) -> Bool) {
    self.evaluate = evaluate
  }
  public func isSatisfied(_ value: (String) -> String) -> Bool { evaluate(value) }
  public func and(_ other: SettingCondition) -> SettingCondition {
    SettingCondition { evaluate($0) && other.evaluate($0) }
  }
  public func or(_ other: SettingCondition) -> SettingCondition {
    SettingCondition { evaluate($0) || other.evaluate($0) }
  }
  public static func isOn(_ key: String) -> SettingCondition {
    SettingCondition { ["true", "1"].contains($0(key).lowercased()) }
  }
  public static func isOff(_ key: String) -> SettingCondition {
    let on = isOn(key)
    return SettingCondition { !on.evaluate($0) }
  }
  public static func isPositive(_ key: String) -> SettingCondition {
    SettingCondition { (Double($0(key)) ?? 0) > 0 }
  }
  public static func equals(_ key: String, _ value: String) -> SettingCondition {
    SettingCondition { $0(key).lowercased() == value.lowercased() }
  }
}

public enum SettingReloadScope: Int, Comparable, Sendable {
  case hot = 0
  case reconnectLive = 1
  case restartEngine = 2
  public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

public struct SettingDefinition: Identifiable, Sendable {
  public let (key, title, help): (String, String, String)
  public let (group, section, kind): (SettingGroup, String, SettingKind)
  public let (prompt, unit, enabledWhen): (String?, SettingUnit?, SettingCondition?)
  public let (defaultValue, reloadScope): (String, SettingReloadScope)
  public var restartsEngine: Bool { reloadScope == .restartEngine }
  let apply: @Sendable (inout EngineConfiguration, String) -> Void
  let resetToDefault: @Sendable (inout EngineConfiguration) -> Void
  public var id: String { key }
  typealias Path<T> = WritableKeyPath<EngineConfiguration, T> & Sendable
  private init<Value: Sendable>(
    _ key: String, _ title: String, _ help: String, _ group: SettingGroup, _ section: String,
    _ kind: SettingKind, _ enabledWhen: SettingCondition?, _ reloadScope: SettingReloadScope,
    _ keyPath: Path<Value>, _ defaultTyped: Value, _ defaultText: String, prompt: String? = nil,
    unit: SettingUnit? = nil,
    parse: @escaping @Sendable (String, Value) -> Value
  ) {
    (self.key, self.title, self.help) = (key, title, help)
    (self.group, self.section, self.kind) = (group, section, kind)
    (self.prompt, self.unit, self.enabledWhen) = (prompt, unit, enabledWhen)
    self.defaultValue = defaultText
    self.reloadScope = reloadScope
    apply = { $0[keyPath: keyPath] = parse($1, $0[keyPath: keyPath]) }
    resetToDefault = { $0[keyPath: keyPath] = defaultTyped }
  }
  static func toggle(
    _ key: String, title: String, help: String, group: SettingGroup, section: String,
    enabledWhen: SettingCondition? = nil, reloadScope: SettingReloadScope = .restartEngine,
    _ keyPath: Path<Bool>, default defaultValue: Bool
  ) -> Self {
    Self(
      key, title, help, group, section, .toggle, enabledWhen, reloadScope, keyPath, defaultValue,
      String(defaultValue)
    ) { raw, _ in
      raw.lowercased() == "true" || raw == "1"
    }
  }
  static func text(
    _ key: String, title: String, help: String, group: SettingGroup, section: String,
    prompt: String? = nil, enabledWhen: SettingCondition? = nil,
    reloadScope: SettingReloadScope = .restartEngine, _ keyPath: Path<String>,
    default defaultValue: String, trim: Bool = false
  ) -> Self {
    Self(
      key, title, help, group, section, .text, enabledWhen, reloadScope, keyPath, defaultValue,
      defaultValue, prompt: prompt
    ) { raw, _ in
      trim ? raw.trimmingCharacters(in: .whitespacesAndNewlines) : raw
    }
  }
  static func optionalText(
    _ key: String, title: String, help: String, group: SettingGroup, section: String,
    prompt: String? = nil, enabledWhen: SettingCondition? = nil,
    reloadScope: SettingReloadScope = .restartEngine, _ keyPath: Path<String?>,
    maxLength: Int? = nil
  ) -> Self {
    Self(
      key, title, help, group, section, .text, enabledWhen, reloadScope, keyPath, nil, "",
      prompt: prompt
    ) { raw, _ in
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { return nil }
      return maxLength.map { String(trimmed.prefix($0)) } ?? trimmed
    }
  }
  static func microphone(
    _ key: String, title: String, help: String, group: SettingGroup, section: String,
    enabledWhen: SettingCondition? = nil, reloadScope: SettingReloadScope = .restartEngine,
    _ keyPath: Path<String>, default defaultValue: String = ""
  ) -> Self {
    Self(
      key, title, help, group, section, .microphone, enabledWhen, reloadScope, keyPath,
      defaultValue, defaultValue
    ) { raw, _ in raw }
  }
  static func integer(
    _ key: String, title: String, help: String, group: SettingGroup, section: String,
    range: ClosedRange<Int>, unit: SettingUnit? = nil, enabledWhen: SettingCondition? = nil,
    reloadScope: SettingReloadScope = .restartEngine, _ keyPath: Path<Int>,
    default defaultValue: Int
  ) -> Self {
    Self(
      key, title, help, group, section, .integer(range), enabledWhen, reloadScope, keyPath,
      defaultValue, String(defaultValue), unit: unit
    ) { raw, current in
      guard let parsed = Int(raw) else { return current }
      return min(range.upperBound, max(range.lowerBound, parsed))
    }
  }
  static func decimal(
    _ key: String, title: String, help: String, group: SettingGroup, section: String,
    range: ClosedRange<Double>, format: String, unit: SettingUnit? = nil,
    enabledWhen: SettingCondition? = nil, reloadScope: SettingReloadScope = .restartEngine,
    clamp: Bool = true, requireFinite: Bool = false, requireNonNegative: Bool = false,
    _ keyPath: Path<Double>, default defaultValue: Double
  ) -> Self {
    let locale = Locale(identifier: "en_US_POSIX")
    return Self(
      key, title, help, group, section, .decimal(range), enabledWhen, reloadScope, keyPath,
      defaultValue, String(format: format, locale: locale, defaultValue), unit: unit
    ) { raw, current in
      guard let parsed = Double(raw) else { return current }
      if requireFinite && !parsed.isFinite { return current }
      if requireNonNegative && !(parsed >= 0) { return current }
      return clamp ? min(range.upperBound, max(range.lowerBound, parsed)) : parsed
    }
  }
  static func choice(
    _ key: String, title: String, help: String, group: SettingGroup, section: String,
    options: [String], enabledWhen: SettingCondition? = nil,
    reloadScope: SettingReloadScope = .restartEngine, validate: Bool = false,
    _ keyPath: Path<String>, default defaultValue: String
  ) -> Self {
    Self(
      key, title, help, group, section, .choice(options), enabledWhen, reloadScope, keyPath,
      defaultValue, defaultValue
    ) { raw, current in
      let lowered = raw.lowercased()
      if validate && !options.contains(lowered) { return current }
      return lowered
    }
  }
  static func list(
    _ key: String, title: String, help: String, group: SettingGroup, section: String,
    prompt: String? = nil, reloadScope: SettingReloadScope = .restartEngine,
    _ keyPath: Path<[String]>, default defaultValue: [String], defaultText: String,
    parse: @escaping @Sendable (String, [String]) -> [String]
  ) -> Self {
    Self(
      key, title, help, group, section, .text, nil, reloadScope, keyPath, defaultValue, defaultText,
      prompt: prompt, parse: parse)
  }
}

public enum SettingCatalog {
  private static func price(
    _ key: String, _ title: String, _ path: SettingDefinition.Path<Double>, _ value: Double
  ) -> SettingDefinition {
    .decimal(
      key, title: title, help: "US dollars per million tokens, used for cost estimates.",
      group: .advanced, section: "Pricing", range: 0...1000, format: "%.2f",
      unit: .usdPerMillionTokens,
      reloadScope: .hot, clamp: false, requireNonNegative: true, path, default: value)
  }
  public static let all: [SettingDefinition] = [
    .choice(
      "HOTKEY", title: "Dictation shortcut",
      help: "Hold this key to dictate. Fn requires “Do Nothing” in Keyboard settings.",
      group: .general, section: "Shortcut",
      options: [
        "fn", "right_option", "left_option", "right_control", "left_control", "right_cmd",
        "left_cmd", "f13", "f14", "f15", "f16", "f17", "f18", "f19", "f20",
      ], \.hotkey, default: "fn"),
    .choice(
      "HOTKEY_MODE", title: "Shortcut behavior",
      help: "Hold to speak, or press once to start and again to finish.", group: .general,
      section: "Shortcut", options: ["push_to_talk", "toggle"], \.hotkeyMode,
      default: "push_to_talk"),
    .decimal(
      "HOLD_TO_LOCK", title: "Hold to lock",
      help: "Seconds before a held shortcut locks recording. Zero disables it.", group: .general,
      section: "Shortcut", range: 0...60, format: "%.1f", unit: .seconds,
      enabledWhen: .equals("HOTKEY_MODE", "push_to_talk"), \.holdToLockSec, default: 15.0),
    .decimal(
      "LOCK_LIMIT", title: "Locked recording limit",
      help:
        "Maximum seconds for hands-free recording. Zero removes the limit. Every dictation still ends before the 10 minute live session limit.",
      group: .general, section: "Shortcut", range: 0...600, format: "%.1f", unit: .seconds,
      enabledWhen: .isPositive("HOLD_TO_LOCK").and(.equals("HOTKEY_MODE", "push_to_talk")),
      \.lockLimitSec, default: 120.0),
    .toggle(
      "SOUND_FEEDBACK", title: "Play dictation sounds",
      help: "Quiet cues when recording starts, finishes, locks, or fails.", group: .general,
      section: "Sounds", reloadScope: .hot, \.soundFeedback, default: false),
    .toggle(
      "RELEASE_SOUND", title: "Play a release cue",
      help: "An additional short cue when you release the shortcut.", group: .general,
      section: "Sounds", enabledWhen: .isOn("SOUND_FEEDBACK"), reloadScope: .hot, \.releaseSound,
      default: false),
    .toggle(
      "RESTORE_CLIPBOARD", title: "Restore clipboard",
      help:
        "Restore the clipboard unless you copied something new. Tok skips the paste if it can’t save the clipboard, including file promises and items over 5 MiB.",
      group: .general, section: "Pasting", \.restoreClipboard, default: true),
    .toggle(
      "TRAILING_SPACE", title: "Add a trailing space",
      help: "Keep consecutive dictations separated.", group: .general, section: "Pasting",
      \.trailingSpace, default: true),
    .toggle(
      "AX_INJECTION_ENABLED", title: "Insert directly when supported",
      help:
        "Insert text through Accessibility in apps that support it, without using the clipboard. Other apps still get a normal paste.",
      group: .general, section: "Pasting", reloadScope: .hot, \.axInjectionEnabled, default: false),
    .integer(
      "TYPING_WPM", title: "Typing speed",
      help: "Your typing speed. Stats uses it to estimate the time dictation saves.",
      group: .general, section: "Dictation stats", range: 10...200, unit: .wordsPerMinute,
      reloadScope: .hot, \.typingWordsPerMinute, default: 40),
    .toggle(
      "SMART_TRANSCRIPTION", title: "Clean up during live transcription",
      help:
        "Ask the live model to remove fillers and format numbers and dates, using the existing transcription request.",
      group: .transcription, section: "Cleanup", reloadScope: .reconnectLive, \.smartTranscription,
      default: true),
    .toggle(
      "POST_PROCESS_ENABLED", title: "Polish dictations before pasting",
      help:
        "Send the transcript through an optional cleanup pass for punctuation, numbers, and lists. Adds response time and API usage. Off by default.",
      group: .transcription, section: "Cleanup", \.postProcessEnabled, default: false),
    .toggle(
      "POST_PROCESS_APP_CONTEXT", title: "Adapt formatting to the app",
      help:
        "When cleanup is enabled, include the destination app name and identifier. Window titles and contents are not sent.",
      group: .transcription, section: "Cleanup", enabledWhen: .isOn("POST_PROCESS_ENABLED"),
      \.postProcessAppContext, default: false),
    .list(
      "LANGUAGE_CODES", title: "Languages",
      help:
        "Comma-separated language codes, such as en-IN,hi-IN,mr-IN. Use auto for unrestricted recognition.",
      group: .transcription, section: "Languages", prompt: "en-IN,hi-IN,mr-IN",
      reloadScope: .reconnectLive, \.languageCodes, default: ["en-IN", "hi-IN", "mr-IN"],
      defaultText: "en-IN,hi-IN,mr-IN"
    ) { value, fallback in EngineConfiguration.parseLanguages(value, fallback: fallback) },
    .microphone(
      "INPUT_DEVICE", title: "Microphone",
      help:
        "System Default follows your Mac’s sound settings. Automatic uses the built-in microphone with the lid open and an external microphone with it closed.",
      group: .audio, section: "Microphone", \.inputDevice),
    .toggle(
      "KEEP_MICROPHONE_WARM", title: "Keep microphone ready",
      help:
        "Keep capturing between dictations for pre-roll. macOS will show microphone use while idle.",
      group: .audio, section: "Microphone", \.keepMicrophoneWarm, default: false),
    .integer(
      "MIC_WARM_HOLD_SECONDS", title: "Keep microphone ready after dictation",
      help:
        "Set a time such as 25 seconds to keep the microphone ready briefly after a spoken dictation so the next one starts faster. macOS shows the microphone indicator during that time. Audio stays in memory between dictations. Zero turns this off.",
      group: .audio, section: "Microphone", range: 0...300, unit: .seconds,
      enabledWhen: .isOff("KEEP_MICROPHONE_WARM"), reloadScope: .hot, \.micWarmHoldSeconds,
      default: 0),
    .integer(
      "MIC_IDLE_TIMEOUT", title: "Release an idle microphone",
      help:
        "Seconds before releasing warm capture. Zero keeps it open. Applies only when “Keep microphone ready” is on.",
      group: .audio, section: "Microphone", range: 0...7200, unit: .seconds,
      enabledWhen: .isOn("KEEP_MICROPHONE_WARM"), \.micIdleTimeoutSec, default: 300),
    .toggle(
      "DUCK_AUDIO", title: "Lower other audio while dictating",
      help: "Restore the volume after capture. Your manual volume changes take priority.",
      group: .audio, section: "Other audio", \.duckAudio, default: false),
    .decimal(
      "DUCK_FRACTION", title: "Background volume fraction",
      help: "How much output volume to keep while dictating, from zero to one.", group: .audio,
      section: "Other audio", range: 0...1, format: "%.1f", enabledWhen: .isOn("DUCK_AUDIO"),
      \.duckFraction, default: 0.2),
    .toggle(
      "SHOW_HUD", title: "Show dictation overlay",
      help: "A small overlay follows your dictation without taking keyboard focus.",
      group: .appearance, section: "Overlay", reloadScope: .hot, \.showHUD, default: true),
    .toggle(
      "HUD_FOLLOW_FOCUS", title: "Follow the focused display",
      help: "Show the overlay on the display where you are writing.", group: .appearance,
      section: "Overlay", enabledWhen: .isOn("SHOW_HUD"), reloadScope: .hot, \.hudFollowFocus,
      default: true),
    .choice(
      "HUD_REVEAL", title: "Overlay motion", help: "Preview the entrance and exit before choosing.",
      group: .appearance, section: "Overlay",
      options: ["drift", "slide", "bloom", "unfurl", "morph"], enabledWhen: .isOn("SHOW_HUD"),
      reloadScope: .hot, validate: true, \.hudRevealStyle, default: "drift"),
    .toggle(
      "HUD_PARTICLES", title: "Ambient particles",
      help: "Optional particles while listening. Disabled with Reduce Motion.", group: .appearance,
      section: "Overlay", enabledWhen: .isOn("SHOW_HUD"), reloadScope: .hot, \.hudParticles,
      default: false),
    .toggle(
      "PRIVACY_MODE", title: "Hide dictated words on screen",
      help: "Hide live words in the overlay and menu. Local history is controlled separately.",
      group: .privacy, section: "On screen", reloadScope: .hot, \.privacyMode, default: false),
    .list(
      "CUSTOM_VOCABULARY", title: "Additional terms",
      help: "Comma-separated words or wrong => right replacements.", group: .vocabulary,
      section: "Terms", prompt: "Kubernetes, gemini => Gemini", reloadScope: .reconnectLive,
      \.customVocabulary, default: [], defaultText: ""
    ) { value, _ in EngineConfiguration.parseVocabulary(from: value) },
    .text(
      "CUSTOM_VOCABULARY_FILE", title: "Vocabulary file",
      help: "Edit terms and replacements in the Vocabulary window.", group: .vocabulary,
      section: "Terms", prompt: "vocabulary.txt", reloadScope: .reconnectLive,
      \.customVocabularyFile, default: "vocabulary.txt"),
    .text(
      "ANALYZE_CONTEXT", title: "Your work and terminology",
      help: "Optional context to help vocabulary suggestions understand your domain.",
      group: .vocabulary, section: "Suggestions", prompt: "Cloud architecture and payments",
      reloadScope: .hot, \.analyzeContext, default: ""),
    .toggle(
      "LEARN_CORRECTIONS", title: "Learn from typed corrections",
      help:
        "Observe word corrections after a paste. Only word pairs are stored, never the surrounding field.",
      group: .vocabulary, section: "Corrections", \.learnCorrections, default: false),
    .integer(
      "LEARN_DELAY_MS", title: "Correction observation delay",
      help: "Milliseconds after a paste before checking for a correction.", group: .vocabulary,
      section: "Corrections", range: 2000...60000, unit: .milliseconds,
      enabledWhen: .isOn("LEARN_CORRECTIONS"), \.learnDelayMs, default: 8000),
    .toggle(
      "HISTORY", title: "Save dictation history", help: "Store dictations locally on this Mac.",
      group: .privacy, section: "Local history", \.historyEnabled, default: true),
    .integer(
      "HISTORY_RETENTION_DAYS", title: "History retention",
      help: "Days to retain history. Zero keeps it indefinitely.", group: .privacy,
      section: "Local history", range: 0...3650, unit: .days, reloadScope: .hot,
      \.historyRetentionDays, default: 0),
    .toggle(
      "STATS", title: "Track dictation stats",
      help:
        "Count words, dictations, speaking time, and time saved in a local stats database. No transcripts are stored there.",
      group: .privacy, section: "Dictation stats", reloadScope: .hot, \.statsEnabled, default: true),
    .toggle(
      "STATS_WORDS", title: "Track word usage",
      help:
        "Count how often each word is dictated for the most and least used lists. Stored as per-day counts, never as sentences.",
      group: .privacy, section: "Dictation stats", enabledWhen: .isOn("STATS"), reloadScope: .hot,
      \.statsWordsEnabled, default: true),
    .toggle(
      "SHARE_USAGE_METRICS", title: "Share anonymous usage metrics",
      help:
        "Off by default. Records counts, categories, and timing buckets only. Never transcripts, audio, vocabulary, or your API key. See PRIVACY.md.",
      group: .privacy, section: "Usage metrics", reloadScope: .hot, \.shareUsageMetrics,
      default: false),
    .text(
      "GEMINI_LIVE_MODEL", title: "Live model", help: "Used for streaming transcription.",
      group: .advanced, section: "Models", reloadScope: .reconnectLive, \.geminiLiveModel,
      default: ModelCatalog.recommendedLiveModel),
    .text(
      "GEMINI_MODEL", title: "Fallback model",
      help: "Used when the live connection cannot finish a dictation.", group: .advanced,
      section: "Models", \.geminiModel, default: ModelCatalog.recommendedRESTModel),
    .text(
      "ANALYZE_MODEL", title: "Vocabulary analysis model",
      help: "Used only when you request suggestions from history.", group: .advanced,
      section: "Models", reloadScope: .hot, \.analyzeModel,
      default: ModelCatalog.defaultAnalyzeModel),
    .text(
      "POST_PROCESS_MODEL", title: "Cleanup model",
      help: "Uses Gemini Helium by default. Check the cleanup token prices if you change models.",
      group: .advanced, section: "Cleanup", enabledWhen: .isOn("POST_PROCESS_ENABLED"),
      \.postProcessModel, default: ModelCatalog.defaultCleanupModel, trim: true),
    .integer(
      "POST_PROCESS_TIMEOUT_MS", title: "Maximum cleanup wait",
      help:
        "Milliseconds before using the original transcript. Failed cleanup never blocks delivery indefinitely.",
      group: .advanced, section: "Cleanup", range: 500...10000, unit: .milliseconds,
      enabledWhen: .isOn("POST_PROCESS_ENABLED"), \.postProcessTimeoutMs, default: 2500),
    .toggle(
      "ENABLE_LIVE_WEBSOCKET", title: "Stream while speaking",
      help: "Use the live connection for lower settlement latency.", group: .advanced,
      section: "Streaming", reloadScope: .reconnectLive, \.enableLiveWebSocket, default: true),
    .decimal(
      "REST_FALLBACK_TIMEOUT", title: "Fallback delay",
      help: "Seconds to wait before also trying the fallback route.", group: .advanced,
      section: "Streaming", range: 0.1...30, format: "%.1f", unit: .seconds, clamp: false,
      \.restFallbackTimeout, default: 4.0),
    .integer(
      "CHUNK_MS", title: "Streaming frame size",
      help: "Milliseconds of audio sent in each streaming frame.", group: .advanced,
      section: "Streaming", range: 20...500, unit: .milliseconds, reloadScope: .reconnectLive,
      \.chunkMs, default: 100),
    .integer(
      "SILENCE_FLUSH_MS", title: "Trailing silence",
      help: "Milliseconds of synthetic silence sent to help finalize the final word.",
      group: .advanced, section: "Streaming", range: 0...2000, unit: .milliseconds,
      reloadScope: .reconnectLive, \.silenceFlushMs, default: 200),
    .toggle(
      "WS_ENDPOINT_ALIGNED", title: "Use aligned end signals",
      help:
        "Send only the documented end-of-turn signal. Turn off to compare latency and last-word accuracy with the earlier triple signal.",
      group: .advanced, section: "Streaming", reloadScope: .reconnectLive, \.wsEndpointAligned,
      default: true),
    .integer(
      "PRE_ROLL_MS", title: "Pre-roll",
      help: "Milliseconds retained before pressing the shortcut when warm capture is enabled.",
      group: .advanced, section: "Capture timing", range: 0...1000, unit: .milliseconds,
      enabledWhen: .isOn("KEEP_MICROPHONE_WARM").or(.isPositive("MIC_WARM_HOLD_SECONDS")),
      \.preRollMs, default: 400),
    .integer(
      "POST_ROLL_MS", title: "Trailing quiet window",
      help: "Milliseconds of quiet needed before finishing capture.", group: .advanced,
      section: "Capture timing", range: 0...500, unit: .milliseconds, \.postRollMs, default: 250),
    .integer(
      "POST_ROLL_MIN_MS", title: "Minimum trailing capture",
      help: "Milliseconds recorded after release even when the room is already quiet.",
      group: .advanced, section: "Capture timing", range: 0...250, unit: .milliseconds,
      \.postRollMinMs, default: 30),
    .integer(
      "POST_ROLL_MAX_MS", title: "Maximum trailing capture",
      help: "Milliseconds to wait for speech after release, at most.", group: .advanced,
      section: "Capture timing", range: 0...5000, unit: .milliseconds, \.postRollMaxMs,
      default: 1500),
    .decimal(
      "TRAIL_SILENCE_DB", title: "Quiet threshold",
      help: "Audio below this level in dBFS counts as quiet.", group: .advanced,
      section: "Capture timing", range: (-80)...(-10), format: "%.1f", unit: .decibels,
      \.trailSilenceDb, default: -40.0),
    .decimal(
      "QUIET_MARGIN_DB", title: "Noisy-room margin",
      help:
        "In a noisy room, audio this many dB above the room's own level still counts as quiet. 0 uses the quiet threshold alone.",
      group: .advanced, section: "Capture timing", range: 0...20, format: "%.0f", unit: .decibels,
      \.quietMarginDb, default: 8),
    .choice(
      "VAD_MODE", title: "Speech boundary detection",
      help:
        "Manual uses the shortcut. Tuned and automatic use server speech detection. Hybrid tests experimental pre-release endpointing.",
      group: .advanced, section: "Speech detection",
      options: ["manual", "tuned", "auto", "hybrid"], reloadScope: .reconnectLive, validate: true,
      \.vadMode, default: "manual"),
    .integer(
      "VAD_SILENCE_MS", title: "Server quiet window",
      help: "Milliseconds of silence before the tuned server mode finishes speech.",
      group: .advanced, section: "Speech detection", range: 200...5000, unit: .milliseconds,
      enabledWhen: .equals("VAD_MODE", "tuned"), reloadScope: .reconnectLive, \.vadSilenceMs,
      default: 1500),
    price("LIVE_INPUT_PRICE_PER_1M", "Live input price", \.liveInputPricePer1M, 2.50),
    price("LIVE_OUTPUT_PRICE_PER_1M", "Live output price", \.liveOutputPricePer1M, 15.00),
    price("REST_INPUT_PRICE_PER_1M", "REST input price", \.restInputPricePer1M, 1.25),
    price("REST_OUTPUT_PRICE_PER_1M", "REST output price", \.restOutputPricePer1M, 7.50),
    .decimal(
      "POST_PROCESS_INPUT_PRICE_PER_1M", title: "Cleanup input price",
      help: "US dollars per million input tokens, used for cleanup cost estimates.",
      group: .advanced, section: "Pricing", range: 0...1000, format: "%.2f",
      unit: .usdPerMillionTokens, enabledWhen: .isOn("POST_PROCESS_ENABLED"), requireFinite: true,
      \.postProcessInputPricePer1M, default: 1.50),
    .decimal(
      "POST_PROCESS_OUTPUT_PRICE_PER_1M", title: "Cleanup output price",
      help:
        "USD per million output tokens, including reported thinking tokens. Costs remain unknown when usage is not reported.",
      group: .advanced, section: "Pricing", range: 0...1000, format: "%.2f",
      unit: .usdPerMillionTokens, enabledWhen: .isOn("POST_PROCESS_ENABLED"), requireFinite: true,
      \.postProcessOutputPricePer1M, default: 7.50),
    .text(
      "HISTORY_DB", title: "History database path",
      help: "Empty uses Tok’s Application Support folder.", group: .advanced, section: "Storage",
      prompt: "Application Support folder", \.historyDbPath, default: ""),
    .choice(
      "LOG_LEVEL", title: "Diagnostic detail",
      help: "Normal records essential events. Verbose includes additional engineering detail.",
      group: .advanced, section: "Diagnostics", options: ["normal", "verbose"], reloadScope: .hot,
      \.logLevel, default: "normal"),
    .optionalText(
      "EXPERIMENT_TAG", title: "Experiment label",
      help: "Stored with each dictation so measurements can be grouped. Leave empty normally.",
      group: .advanced, section: "Diagnostics", reloadScope: .hot, \.experimentTag, maxLength: 64),
  ]
}
