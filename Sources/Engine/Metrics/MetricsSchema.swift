// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

public enum MetricValue: Equatable, Sendable {
  case string(String)
  case int(Int)
  case bool(Bool)
  case null
  var json: Any {
    switch self {
    case .string(let value): value
    case .int(let value): value
    case .bool(let value): value
    case .null: NSNull()
    }
  }
}

public enum MetricsBucket {
  private static func bucket(_ value: Double?, _ limits: [Int]) -> MetricValue {
    guard let value, value.isFinite else { return .null }
    guard let i = limits.firstIndex(where: { value < Double($0) }) else {
      return .string("\(limits.last!)+")
    }
    return .string(i == 0 ? "<\(limits[i])" : "\(limits[i - 1])-\(limits[i])")
  }
  public static func latency(_ milliseconds: Double?) -> MetricValue {
    bucket(milliseconds, [500, 1000, 2000, 4000])
  }
  public static func audio(_ seconds: Double?) -> MetricValue { bucket(seconds, [2, 5, 15, 60]) }
  public static func days(_ days: Int) -> MetricValue {
    switch days {
    case ...0: .string("0")
    case 1...7: .string("1-7")
    case 8...30: .string("8-30")
    case 31...90: .string("31-90")
    default: .string("90+")
    }
  }
  public static func category(_ value: String?, allowed: Set<String>, empty: String = "none")
    -> MetricValue
  {
    guard let value, !value.isEmpty else { return .string(empty) }
    return .string(allowed.contains(value) ? value : "other")
  }
}

public struct MetricFieldDefinition: Sendable {
  public let (name, kind, description): (String, String, String)
  public init(_ name: String, kind: String, _ description: String) {
    (self.name, self.kind, self.description) = (name, kind, description)
  }
}

public struct MetricEventDefinition: Sendable {
  public let (name, description): (String, String)
  public let fields: [MetricFieldDefinition]
  public init(_ name: String, _ description: String, fields: [MetricFieldDefinition]) {
    (self.name, self.description, self.fields) = (name, description, fields)
  }
  public var fieldNames: Set<String> { Set(fields.map(\.name)) }
}

public struct MetricEnvelope: Sendable {
  public var (installID, appVersion, build): (String, String, String)
  public var (osVersion, arch, date): (String, String, Date)
  public init(
    installID: String, appVersion: String, build: String, osVersion: String, arch: String,
    date: Date = Date()
  ) {
    (self.installID, self.appVersion, self.build) = (installID, appVersion, build)
    (self.osVersion, self.arch, self.date) = (osVersion, arch, date)
  }
  var fields: [String: MetricValue] {
    let hour = String(date.ISO8601Format().prefix(13))
    return [
      "schema": .int(MetricsSchema.version), "install_id": .string(installID),
      "hour": .string(hour), "app_version": .string(appVersion), "build": .string(build),
      "os_version": .string(osVersion), "arch": .string(arch),
    ]
  }
}

public struct MetricEvent: Equatable, Sendable {
  public let name: String
  public let fields: [String: MetricValue]
  public init(name: String, envelope: MetricEnvelope, fields: [String: MetricValue]) {
    self.name = name
    var merged = envelope.fields
    merged["event"] = .string(name)
    for (key, value) in fields { merged[key] = value }
    self.fields = merged
  }
  public var undocumentedKeys: Set<String> {
    let allowed = Set(MetricsSchema.common.map(\.name))
      .union(MetricsSchema.definition(named: name)?.fieldNames ?? [])
    return Set(fields.keys).subtracting(allowed)
  }
  public func json() throws -> Data {
    let object = fields.mapValues(\.json)
    return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
  }
  public static func launch(
    envelope: MetricEnvelope, configuration config: EngineConfiguration, daysSinceInstall: Int
  ) -> MetricEvent {
    let languages = config.languageCodes
    return MetricEvent(
      name: "app_launched", envelope: envelope,
      fields: [
        "days_since_install": MetricsBucket.days(daysSinceInstall),
        "language_count": .int(languages.count),
        "non_english": .bool(languages.contains { !$0.lowercased().hasPrefix("en") }),
        "smart_transcription": .bool(config.smartTranscription),
        "post_process": .bool(config.postProcessEnabled),
        "hotkey_mode": MetricsBucket.category(
          config.hotkeyMode, allowed: ["push_to_talk", "toggle"]), "overlay": .bool(config.showHUD),
        "sounds": .bool(config.soundFeedback), "privacy_mode": .bool(config.privacyMode),
        "history": .bool(config.historyEnabled),
        "warm_microphone": .bool(config.keepMicrophoneWarm),
      ])
  }
  public static func setup(
    envelope: MetricEnvelope, microphone: Bool, accessibility: Bool, inputMonitoring: Bool,
    apiKey: Bool
  ) -> MetricEvent {
    MetricEvent(
      name: "setup_state", envelope: envelope,
      fields: [
        "microphone": .bool(microphone), "accessibility": .bool(accessibility),
        "input_monitoring": .bool(inputMonitoring), "api_key": .bool(apiKey),
        "complete": .bool(microphone && accessibility && inputMonitoring && apiKey),
      ])
  }
  public static func dictation(envelope: MetricEnvelope, record r: TurnRecord) -> MetricEvent {
    let route = r.isLiveRoute.map { $0 ? "live" : "fallback" } ?? "none"
    return MetricEvent(
      name: "dictation", envelope: envelope,
      fields: [
        "outcome": MetricsBucket.category(
          r.outcome, allowed: ["success", "empty", "error", "delivery_failed"], empty: "other"),
        "route": .string(route),
        "delivery": MetricsBucket.category(
          r.deliveryOutcome, allowed: ["dispatched", "copied", "failed"]),
        "finish": MetricsBucket.category(
          r.finishMode,
          allowed: ["release", "lock_press", "lock_limit", "session_limit", "input_interrupted"],
          empty: "other"), "latency": MetricsBucket.latency(r.totalMs),
        "audio": MetricsBucket.audio(r.audioSeconds), "smart": .bool(r.smartMode),
        "cleanup": MetricsBucket.category(
          r.postProcessing?.status,
          allowed: ["off", "completed", "skipped", "timed_out", "failed"], empty: "off"),
        "had_error": .bool(!(r.error ?? "").isEmpty),
        "input_tokens": r.inputTokens.map(MetricValue.int) ?? .null,
        "output_tokens": r.outputTokens.map(MetricValue.int) ?? .null,
      ])
  }
}

public enum MetricsSchema {
  public static let version = 1
  public static let common: [MetricFieldDefinition] = [
    .init("event", kind: "name", "Which event this is."),
    .init("schema", kind: "integer", "Schema version, currently 1."),
    .init(
      "install_id", kind: "random id",
      "Random identifier created on this Mac, rotated every 90 days, resettable in Settings."),
    .init("hour", kind: "timestamp", "UTC hour the event happened, no minutes."),
    .init("app_version", kind: "text", "Tok version, such as 0.1.3."),
    .init("build", kind: "text", "Tok build number."),
    .init("os_version", kind: "text", "macOS version, such as 15.6."),
    .init("arch", kind: "category", "arm64 or x86_64."),
  ]
  public static let events: [MetricEventDefinition] = [
    .init(
      "app_launched", "Tok started.",
      fields: [
        .init("days_since_install", kind: "bucket", "0, 1-7, 8-30, 31-90, or 90+."),
        .init("language_count", kind: "integer", "Number of configured languages."),
        .init("non_english", kind: "boolean", "Whether any configured language is not English."),
        .init("smart_transcription", kind: "boolean", "Live cleanup setting."),
        .init("post_process", kind: "boolean", "Polish before pasting setting."),
        .init("hotkey_mode", kind: "category", "push_to_talk or toggle."),
        .init("overlay", kind: "boolean", "Dictation overlay setting."),
        .init("sounds", kind: "boolean", "Dictation sounds setting."),
        .init("privacy_mode", kind: "boolean", "Hide dictated words setting."),
        .init("history", kind: "boolean", "Local history setting."),
        .init("warm_microphone", kind: "boolean", "Keep microphone ready setting."),
      ]),
    .init(
      "setup_state", "Permissions and key state at launch and when setup completes.",
      fields: [
        .init("microphone", kind: "boolean", "Microphone permission granted."),
        .init("accessibility", kind: "boolean", "Accessibility permission granted."),
        .init("input_monitoring", kind: "boolean", "Input Monitoring permission granted."),
        .init("api_key", kind: "boolean", "Whether a key is stored. Never the key."),
        .init("complete", kind: "boolean", "Whether setup is finished."),
      ]),
    .init(
      "dictation", "One dictation finished, with or without text.",
      fields: [
        .init("outcome", kind: "category", "success, empty, error, delivery_failed, or other."),
        .init("route", kind: "category", "live, fallback, or none."),
        .init("delivery", kind: "category", "dispatched, copied, failed, other, or none."),
        .init(
          "finish", kind: "category",
          "release, lock_press, lock_limit, session_limit, input_interrupted, or other."),
        .init(
          "latency", kind: "bucket",
          "Release to delivery in milliseconds: <500, 500-1000, 1000-2000, 2000-4000, or 4000+."),
        .init("audio", kind: "bucket", "Audio seconds: <2, 2-5, 5-15, 15-60, or 60+."),
        .init("smart", kind: "boolean", "Live cleanup was on."),
        .init("cleanup", kind: "category", "off, completed, skipped, timed_out, failed, or other."),
        .init("had_error", kind: "boolean", "Whether an error was recorded."),
        .init("input_tokens", kind: "integer", "Raw input token count from the API, or null."),
        .init("output_tokens", kind: "integer", "Raw output token count from the API, or null."),
      ]),
  ]
  public static func definition(named name: String) -> MetricEventDefinition? {
    events.first { $0.name == name }
  }
  public static func markdown() -> String {
    func table(_ fields: [MetricFieldDefinition]) -> String {
      (["| Field | Kind | Meaning |", "| --- | --- | --- |"] + fields.map(row)).joined(
        separator: "\n")
    }
    return
      (["### Fields on every event", table(common)]
      + events.flatMap {
        ["### \($0.name)", $0.description, table($0.fields)]
      }).joined(separator: "\n\n")
  }
  private static func row(_ field: MetricFieldDefinition) -> String {
    "| `\(field.name)` | \(field.kind) | \(field.description) |"
  }
}
