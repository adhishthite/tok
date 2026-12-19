// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation
import Observation
import TokEngine

@MainActor
@Observable
final class SettingsStore {
  private(set) var hasAPIKey = false
  var apiKeyProvidedByEnvironment: Bool {
    !(ProcessInfo.processInfo.environment["GEMINI_API_KEY"] ?? "").isEmpty
  }
  private(set) var loadError: String?
  /// Why Keychain could not answer for the API key. Nil when it answered, even with no key.
  private(set) var keychainError: KeychainError?
  private(set) var values: [String: String] = [:]
  private(set) var overrides: [String: String] = [:]
  @ObservationIgnored private(set) var configuration = EngineConfiguration()
  /// Reports which settings changed, so DictationStore can apply the narrowest
  /// `SettingReloadScope` that covers them (audit F30). A set containing `everySetting`
  /// means the change is not confined to catalog keys and every consumer must reapply.
  @ObservationIgnored var didChange: ((Set<String>) -> Void)?
  /// Sentinel key for a change that is wider than the catalog: an API key update or an
  /// imported configuration file.
  static let everySetting = "*"
  private static let modelDefaultsMigrationKey = "tok.modelDefaultsMigrationVersion"
  @ObservationIgnored var stageVocabularyImport: ((URL, String) -> Bool)?
  @ObservationIgnored private let defaults: UserDefaults
  /// Seam for tests: defaults to the real Keychain read, so `load()` can be exercised
  /// against injected failures without touching the actual Keychain.
  @ObservationIgnored private let readKey: () throws -> String?
  /// Drops the remembered failure behind `readKey`, so the next read asks Keychain again.
  @ObservationIgnored private let invalidateKeyCache: () -> Void
  @ObservationIgnored private let environmentValue: (String) -> String?
  let supportDirectory: URL
  var vocabularyURL: URL { supportDirectory.appendingPathComponent("vocabulary.txt") }
  var resolvedVocabularyURL: URL {
    let raw = string("CUSTOM_VOCABULARY_FILE")
    let expanded = NSString(string: raw.isEmpty ? vocabularyURL.path : raw).expandingTildeInPath
    return expanded.hasPrefix("/")
      ? URL(fileURLWithPath: expanded) : supportDirectory.appendingPathComponent(expanded)
  }

  /// The vocabulary file contents for the URL they were read from. Rebuilding on every
  /// settings change used to re-read the file each time (audit F30).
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
    self.supportDirectory =
      supportDirectory
      ?? FileManager.default.urls(
        for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent(
        "Tok", isDirectory: true)
    Self.migrateModelDefaults(in: defaults)
  }

  private static func migrateModelDefaults(in defaults: UserDefaults) {
    guard defaults.integer(forKey: modelDefaultsMigrationKey) < 1 else { return }
    let previousDefaults: [(key: String, model: String, prices: (Double, Double)?)] = [
      ("GEMINI_LIVE_MODEL", "gemini-3.5-transcribe-live", (3.50, 21.00)),
      ("GEMINI_MODEL", "gemini-3.5-flash-lite", (0.30, 2.50)),
      ("ANALYZE_MODEL", "gemini-3.7-flash", nil),
      ("POST_PROCESS_MODEL", "gemini-3.5-flash-lite", (0.30, 2.50)),
    ]
    let shipped = Dictionary(
      uniqueKeysWithValues: SettingCatalog.all.map {
        ($0.key, $0.defaultValue)
      })
    for previous in previousDefaults {
      let storedModel = defaults.object(forKey: previous.key)
      guard storedModel == nil || storedModel as? String == previous.model,
        let model = shipped[previous.key]
      else { continue }
      if let prices = previous.prices, let keys = priceKeys(for: previous.key),
        defaults.string(forKey: keys.input).flatMap({ Double($0) }) == prices.0,
        defaults.string(forKey: keys.output).flatMap({ Double($0) }) == prices.1
      {
        defaults.set(shipped[keys.input], forKey: keys.input)
        defaults.set(shipped[keys.output], forKey: keys.output)
      }
      if storedModel != nil { defaults.set(model, forKey: previous.key) }
    }
    defaults.set(1, forKey: modelDefaultsMigrationKey)
  }

  private static func priceKeys(for modelKey: String) -> (input: String, output: String)? {
    let prefix: String
    switch modelKey {
    case "GEMINI_LIVE_MODEL": prefix = "LIVE"
    case "GEMINI_MODEL": prefix = "REST"
    case "POST_PROCESS_MODEL": prefix = "POST_PROCESS"
    default: return nil
    }
    return ("\(prefix)_INPUT_PRICE_PER_1M", "\(prefix)_OUTPUT_PRICE_PER_1M")
  }

  func load() {
    do {
      try FileManager.default.createDirectory(
        at: supportDirectory, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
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
      values = [:]
      overrides = [:]
      for setting in SettingCatalog.all {
        if let value = defaults.string(forKey: setting.key) { values[setting.key] = value }
        if let value = environmentValue(setting.key) {
          overrides[setting.key] = value
        }
      }
      rebuild(rereadVocabulary: true)
      loadError = nil
      keychainError = nil
    } catch let error as KeychainError {
      keychainError = error
      loadError = "Tok can’t read your API key. Unlock your Mac’s keychain, then retry."
    } catch {
      keychainError = nil
      loadError = "Could not load settings. Check file permissions and Keychain access."
    }
  }

  /// Asks Keychain again at once. A failed read is otherwise remembered for 30 seconds, which is
  /// right for the automatic retries and wrong for someone who just unlocked the keychain.
  /// Returns whether Keychain answered.
  @discardableResult
  func retryKeychain() -> Bool {
    invalidateKeyCache()
    load()
    guard loadError == nil else { return false }
    // The failed load skipped every stored setting, so each consumer starts over.
    didChange?([Self.everySetting])
    return true
  }

  func string(_ key: String) -> String {
    overrides[key] ?? values[key] ?? SettingCatalog.all.first(where: { $0.key == key })?
      .defaultValue ?? ""
  }
  func bool(_ key: String) -> Bool { ["true", "1"].contains(string(key).lowercased()) }
  func isOverridden(_ key: String) -> Bool { overrides[key] != nil }
  func set(_ key: String, _ value: String, syncCatalogPrices: Bool = false) {
    guard !isOverridden(key), SettingCatalog.all.contains(where: { $0.key == key }) else { return }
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
      ] {
        if Double(string(priceKey)) != price {
          changes[priceKey] = String(format: "%.2f", locale: locale, price)
        }
      }
    }
    for (changedKey, changedValue) in changes {
      defaults.set(changedValue, forKey: changedKey)
      values[changedKey] = changedValue
    }
    rebuild()
    didChange?(Set(changes.keys))
  }
  func reset() {
    for setting in SettingCatalog.all { defaults.removeObject(forKey: setting.key) }
    values = [:]
    rebuild()
    didChange?(Set(SettingCatalog.all.map(\.key)))
  }

  private func rebuild(rereadVocabulary: Bool = false) {
    var effective = values.merging(overrides) { _, override in override }
    effective["GEMINI_API_KEY"] =
      ProcessInfo.processInfo.environment["GEMINI_API_KEY"].flatMap { $0.isEmpty ? nil : $0 }
      ?? configuration.geminiApiKey
    let vocabulary = vocabularyText(rereading: rereadVocabulary)
    configuration = EngineConfiguration.load(values: effective, vocabularyText: vocabulary)
    configuration.buildId = BuildIdentity.revision
    hasAPIKey = !configuration.geminiApiKey.isEmpty
  }

  /// Reads the vocabulary file only when asked to, or when the resolved path changed.
  /// A write through this store invalidates the cache itself.
  private func vocabularyText(rereading: Bool) -> String? {
    let url = resolvedVocabularyURL
    if !rereading, let cache = vocabularyCache, cache.url == url { return cache.text }
    let text = try? String(contentsOf: url, encoding: .utf8)
    vocabularyCache = (url, text)
    return text
  }

  func validateAndSaveAPIKey(_ key: String) async throws {
    let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
    var candidate = configuration
    candidate.geminiApiKey = trimmed
    try await ServiceProbe.validate(configuration: candidate)
    try Keychain.saveAPIKey(trimmed)
    configuration.geminiApiKey = trimmed
    rebuild()
    // Keychain just took a write, so a load it blocked earlier can finish now.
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
    ] {
      imported.removeValue(forKey: key)
    }
    let rawVocabulary =
      imported["CUSTOM_VOCABULARY_FILE"].flatMap { $0.isEmpty ? nil : $0 } ?? "vocabulary.txt"
    let vocabulary = VocabularyImport.containedURL(path: rawVocabulary, configuration: url)
    let contents = try vocabulary.flatMap {
      FileManager.default.fileExists(atPath: $0.path) ? try ImportTextFile.read($0) : nil
    }
    if let key = importedKey, !key.isEmpty {
      try Keychain.saveAPIKey(key)
      configuration.geminiApiKey = key
    }
    var result = vocabulary == nil ? ConfigurationImportResult.chooseVocabulary : .settingsOnly
    if let contents {
      let vocabularyResult = try addVocabulary(contents)
      imported["CUSTOM_VOCABULARY_FILE"] = vocabularyURL.path
      switch vocabularyResult {
      case .saved: result = .vocabularyAdded
      case .staged: result = .vocabularyStaged
      }
    } else {
      imported.removeValue(forKey: "CUSTOM_VOCABULARY_FILE")
    }
    for setting in SettingCatalog.all {
      if let value = imported[setting.key] {
        defaults.set(value, forKey: setting.key)
        values[setting.key] = value
      }
    }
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
    try FileManager.default.createDirectory(
      at: supportDirectory, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    let existing =
      FileManager.default.fileExists(atPath: vocabularyURL.path)
      ? try String(contentsOf: vocabularyURL, encoding: .utf8) : ""
    try VocabularyImport.merging(contents, into: existing).write(
      to: vocabularyURL, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o600], ofItemAtPath: vocabularyURL.path)
    // The file just changed under the cache, and the path may not change with it.
    vocabularyCache = nil
    return .saved
  }

  func reloadVocabulary() {
    rebuild(rereadVocabulary: true)
    didChange?(["CUSTOM_VOCABULARY_FILE"])
  }
}
