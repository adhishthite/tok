// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation
import Observation
import TokEngine

enum ConfigurationImportResult {
  case settingsOnly, vocabularyAdded, vocabularyStaged, chooseVocabulary

  var message: String {
    switch self {
    case .settingsOnly: "Settings imported. No vocabulary file was found in this folder."
    case .vocabularyAdded: "Settings imported. New vocabulary was added to your existing terms."
    case .vocabularyStaged:
      "Settings imported. Vocabulary was added to the open editor; save there to use it."
    case .chooseVocabulary: "Settings imported. Choose the vocabulary file separately to add it."
    }
  }
}

enum VocabularyImportResult {
  case saved, staged

  var message: String {
    switch self {
    case .saved: "New vocabulary was added to your existing terms."
    case .staged: "Vocabulary added to the open editor. Save there to use the changes."
    }
  }
}

extension SettingCatalog {
  private static let byKey = Dictionary(uniqueKeysWithValues: all.map { ($0.key, $0) })
  static subscript(key: String) -> SettingDefinition? { byKey[key] }
}

@MainActor
@Observable
final class VocabularyEditorModel {
  var contents = "" { didSet { if contents != oldValue { didEdit?() } } }
  var suggestions: [VocabularySuggestion] = []
  var selected: Set<String> = []
  var analyzing = false
  var message: String?
  @ObservationIgnored var didEdit: (() -> Void)?
}

@MainActor
@Observable
final class SettingsStore {
  private(set) var hasAPIKey = false
  private static var environmentKey: String? {
    ProcessInfo.processInfo.environment["GEMINI_API_KEY"].flatMap { $0.isEmpty ? nil : $0 }
  }
  var apiKeyProvidedByEnvironment: Bool { Self.environmentKey != nil }
  private(set) var loadError: String?
  private(set) var keychainError: KeychainError?
  private(set) var values: [String: String] = [:]
  private(set) var overrides: [String: String] = [:]
  @ObservationIgnored private(set) var configuration = EngineConfiguration()
  @ObservationIgnored var didChange: ((Set<String>) -> Void)?
  /// Sentinel for changes wider than catalog keys (API key update or imported configuration).
  static let everySetting = "*"
  private static let modelDefaultsMigrationKey = "tok.modelDefaultsMigrationVersion"
  @ObservationIgnored var stageVocabularyImport: ((URL, String) -> Bool)?
  @ObservationIgnored private let defaults: UserDefaults
  @ObservationIgnored private let readKey: () throws -> String?
  @ObservationIgnored private let invalidateKeyCache: () -> Void
  @ObservationIgnored private let environmentValue: (String) -> String?
  let supportDirectory: URL
  /// Never main: `files.sync` from this main-actor type would deadlock on it.
  @ObservationIgnored let files: SerialFileStore
  var vocabularyURL: URL { supportDirectory.appendingPathComponent("vocabulary.txt") }
  var resolvedVocabularyURL: URL {
    let raw = string("CUSTOM_VOCABULARY_FILE")
    let expanded = NSString(string: raw.isEmpty ? vocabularyURL.path : raw).expandingTildeInPath
    return expanded.hasPrefix("/")
      ? URL(fileURLWithPath: expanded) : supportDirectory.appendingPathComponent(expanded)
  }
  @ObservationIgnored private var vocabularyCache: (url: URL, text: String?)?

  init(
    defaults: UserDefaults = .standard, supportDirectory: URL? = nil,
    environmentValue: @escaping (String) -> String? = { ProcessInfo.processInfo.environment[$0] },
    readKey: @escaping () throws -> String? = Keychain.readAPIKey,
    invalidateKeyCache: @escaping () -> Void = Keychain.invalidateCache
  ) {
    self.defaults = defaults
    self.readKey = readKey
    self.invalidateKeyCache = invalidateKeyCache
    self.environmentValue = environmentValue
    let directory =
      supportDirectory
      ?? FileManager.default.urls(
        for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent(
        "Tok", isDirectory: true)
    self.supportDirectory = directory
    files = SerialFileStore(directory: directory, label: "com.adhishthite.tok.settings-files")
    Self.migrateModelDefaults(in: defaults)
  }

  private static func migrateModelDefaults(in defaults: UserDefaults) {
    guard defaults.integer(forKey: modelDefaultsMigrationKey) < 1 else { return }
    let retired: [(key: String, model: String, prices: (Double, Double)?)] = [
      ("GEMINI_LIVE_MODEL", "gemini-3.5-transcribe-live", (3.50, 21.00)),
      ("GEMINI_MODEL", "gemini-3.5-flash-lite", (0.30, 2.50)),
      ("ANALYZE_MODEL", "gemini-3.7-flash", nil),
      ("POST_PROCESS_MODEL", "gemini-3.5-flash-lite", (0.30, 2.50)),
    ]
    func ship(_ key: String) { defaults.set(SettingCatalog[key]?.defaultValue, forKey: key) }
    func price(_ key: String) -> Double? { defaults.string(forKey: key).flatMap { Double($0) } }
    for previous in retired {
      let stored = defaults.object(forKey: previous.key)
      guard stored == nil || stored as? String == previous.model else { continue }
      if let prices = previous.prices, let keys = priceKeys(for: previous.key),
        price(keys.input) == prices.0, price(keys.output) == prices.1
      {
        ship(keys.input)
        ship(keys.output)
      }
      if stored != nil { ship(previous.key) }
    }
    defaults.set(1, forKey: modelDefaultsMigrationKey)
  }

  private static func priceKeys(for modelKey: String) -> (input: String, output: String)? {
    [
      "GEMINI_LIVE_MODEL": "LIVE", "GEMINI_MODEL": "REST", "POST_PROCESS_MODEL": "POST_PROCESS",
    ][modelKey].map { ("\($0)_INPUT_PRICE_PER_1M", "\($0)_OUTPUT_PRICE_PER_1M") }
  }

  func load() {
    do {
      try files.prepareDirectory()
      #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if !defaults.bool(forKey: "TokImportedDevelopmentConfig"),
          let flag = arguments.firstIndex(of: "--config-file"), arguments.indices.contains(flag + 1)
        {
          try importConfiguration(from: URL(fileURLWithPath: arguments[flag + 1]), notify: false)
          defaults.set(true, forKey: "TokImportedDevelopmentConfig")
        }
      #endif
      configuration.geminiApiKey = try readKey() ?? ""
      (values, overrides) = ([:], [:])
      for key in SettingCatalog.all.map(\.key) {
        values[key] = defaults.string(forKey: key)
        overrides[key] = environmentValue(key)
      }
      rebuild(rereadVocabulary: true)
      (loadError, keychainError) = (nil, nil)
    } catch {
      keychainError = error as? KeychainError
      loadError =
        keychainError == nil
        ? "Could not load settings. Check file permissions and Keychain access."
        : "Tok can’t read your API key. Unlock your Mac’s keychain, then retry."
    }
  }

  /// Bypasses the 30-second failure cache so a user who just unlocked Keychain retries immediately.
  @discardableResult
  func retryKeychain() -> Bool {
    invalidateKeyCache()
    load()
    guard loadError == nil else { return false }
    didChange?([Self.everySetting])
    return true
  }

  func string(_ key: String) -> String {
    overrides[key] ?? values[key] ?? SettingCatalog[key]?.defaultValue ?? ""
  }
  func bool(_ key: String) -> Bool { ["true", "1"].contains(string(key).lowercased()) }
  func isOverridden(_ key: String) -> Bool { overrides[key] != nil }

  func set(_ key: String, _ value: String, syncCatalogPrices: Bool = false) {
    guard !isOverridden(key), SettingCatalog[key] != nil else { return }
    var changes = [key: value]
    if syncCatalogPrices, value != string(key), let slot = ModelCatalog.slot(forSetting: key),
      let keys = Self.priceKeys(for: key), !isOverridden(keys.input), !isOverridden(keys.output),
      let previous = ModelCatalog.prices(for: string(key), in: slot),
      let next = ModelCatalog.prices(for: value, in: slot),
      Double(string(keys.input)) == previous.inputUSDPerMillion,
      Double(string(keys.output)) == previous.outputUSDPerMillion
    {
      let locale = Locale(identifier: "en_US_POSIX")
      for (priceKey, price) in [
        (keys.input, next.inputUSDPerMillion), (keys.output, next.outputUSDPerMillion),
      ] where Double(string(priceKey)) != price {
        changes[priceKey] = String(format: "%.2f", locale: locale, price)
      }
    }
    store(changes)
    rebuild()
    didChange?(Set(changes.keys))
  }

  private func store(_ changes: [String: String]) {
    for (key, value) in changes { defaults.set(value, forKey: key) }
    values.merge(changes) { $1 }
  }

  func reset() {
    let keys = SettingCatalog.all.map(\.key)
    keys.forEach(defaults.removeObject)
    values = [:]
    rebuild()
    didChange?(Set(keys))
  }

  private func rebuild(rereadVocabulary: Bool = false) {
    var effective = values.merging(overrides) { $1 }
    effective["GEMINI_API_KEY"] = Self.environmentKey ?? configuration.geminiApiKey
    let url = resolvedVocabularyURL
    if rereadVocabulary || vocabularyCache?.url != url {
      vocabularyCache = (url, try? String(contentsOf: url, encoding: .utf8))
    }
    configuration = EngineConfiguration.load(
      values: effective, vocabularyText: vocabularyCache?.text)
    configuration.buildId = BuildIdentity.revision
    hasAPIKey = !configuration.geminiApiKey.isEmpty
  }

  func validateAndSaveAPIKey(_ key: String) async throws {
    let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
    var candidate = configuration
    candidate.geminiApiKey = trimmed
    try await ServiceProbe.validate(configuration: candidate)
    try Keychain.saveAPIKey(trimmed)
    configuration.geminiApiKey = trimmed
    rebuild()
    if loadError != nil { load() }
    didChange?([Self.everySetting])
  }

  func testConnection() async throws {
    try await ServiceProbe.validate(configuration: configuration)
  }

  @discardableResult
  func importConfiguration(from source: URL, notify: Bool = true) throws
    -> ConfigurationImportResult
  {
    let url = source.hasDirectoryPath ? source.appendingPathComponent(".env") : source
    var imported = try EnvImporter.read(url)
    let importedKey = imported.removeValue(forKey: "GEMINI_API_KEY")
    for key in [
      "LEARN_CORRECTIONS", "POST_PROCESS_ENABLED", "POST_PROCESS_APP_CONTEXT",
      "KEEP_MICROPHONE_WARM", "MIC_WARM_HOLD_SECONDS", "PRIVACY_MODE", "SHARE_USAGE_METRICS",
      "HISTORY", "STATS", "STATS_WORDS", "HISTORY_DB", "HISTORY_RETENTION_DAYS",
      "AX_INJECTION_ENABLED",
    ] { imported.removeValue(forKey: key) }
    let named = imported.removeValue(forKey: "CUSTOM_VOCABULARY_FILE") ?? ""
    let vocabulary = VocabularyImport.containedURL(
      path: named.isEmpty ? "vocabulary.txt" : named, configuration: url)
    let contents = try vocabulary.flatMap {
      FileManager.default.fileExists(atPath: $0.path) ? try ImportTextFile.read($0) : nil
    }
    if let key = importedKey, !key.isEmpty {
      try Keychain.saveAPIKey(key)
      configuration.geminiApiKey = key
    }
    var result = vocabulary == nil ? ConfigurationImportResult.chooseVocabulary : .settingsOnly
    if let contents {
      result = try addVocabulary(contents) == .saved ? .vocabularyAdded : .vocabularyStaged
      imported["CUSTOM_VOCABULARY_FILE"] = vocabularyURL.path
    }
    store(imported.filter { SettingCatalog[$0.key] != nil })
    rebuild()
    if notify { didChange?([Self.everySetting]) }
    return result
  }

  @discardableResult
  func importVocabulary(from source: URL) throws -> VocabularyImportResult {
    let result = try addVocabulary(ImportTextFile.read(source))
    set("CUSTOM_VOCABULARY_FILE", vocabularyURL.path)
    return result
  }

  private func addVocabulary(_ contents: String) throws -> VocabularyImportResult {
    if stageVocabularyImport?(vocabularyURL, contents) == true { return .staged }
    try files.prepareDirectory()
    let existing =
      FileManager.default.fileExists(atPath: vocabularyURL.path)
      ? try String(contentsOf: vocabularyURL, encoding: .utf8) : ""
    try VocabularyImport.merging(contents, into: existing).write(
      to: vocabularyURL, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o600], ofItemAtPath: vocabularyURL.path)
    vocabularyCache = nil
    return .saved
  }

  func reloadVocabulary() {
    rebuild(rereadVocabulary: true)
    didChange?(["CUSTOM_VOCABULARY_FILE"])
  }
}
