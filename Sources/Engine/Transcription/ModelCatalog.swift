// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

public enum ModelCatalog {
  public enum Slot: Sendable {
    case transcribeLive
    case transcribeRest
    case generalRest
  }

  public struct Entry: Sendable {
    public let id: String
    public let slot: Slot
    public let inputUSDPerMillion: Double
    public let outputUSDPerMillion: Double

    fileprivate init(_ id: String, _ slot: Slot, input: Double, output: Double) {
      self.id = id
      self.slot = slot
      inputUSDPerMillion = input
      outputUSDPerMillion = output
    }
  }

  public static let defaultAnalyzeModel = "gemini-helium"
  public static let defaultCleanupModel = defaultAnalyzeModel
  public static let recommendedLiveModel = "gemini-transcribe-live-1"
  public static let defaultLiveModel = recommendedLiveModel
  public static let recommendedRESTModel = "gemini-transcribe-1"

  private static let currentEntries: [Entry] = [
    Entry(recommendedLiveModel, .transcribeLive, input: 2.50, output: 15.00),
    Entry(recommendedRESTModel, .transcribeRest, input: 1.25, output: 7.50),
    Entry(defaultAnalyzeModel, .generalRest, input: 1.50, output: 7.50),
    Entry("gemini-4-hydrogen", .generalRest, input: 1.50, output: 7.50),
  ]

  // Legacy rates remain available for explicitly entered model IDs.
  public static let entries: [Entry] =
    currentEntries + [
      Entry("gemini-3.5-transcribe-live", .transcribeLive, input: 3.50, output: 21.00),
      Entry("gemini-3.5-flash-lite", .generalRest, input: 0.30, output: 2.50),
      Entry("gemini-3.8-flash", .generalRest, input: 1.50, output: 7.50),
    ]

  public static func models(for slot: Slot) -> [String] {
    currentEntries.filter { $0.slot == slot }.map(\.id)
  }

  public static func prices(for model: String, in slot: Slot) -> Entry? {
    entries.first {
      $0.id == model && ($0.slot == slot || (slot == .transcribeRest && $0.slot == .generalRest))
    }
  }

  public static func slot(forSetting key: String) -> Slot? {
    switch key {
    case "GEMINI_LIVE_MODEL": .transcribeLive
    case "GEMINI_MODEL": .transcribeRest
    case "ANALYZE_MODEL", "POST_PROCESS_MODEL": .generalRest
    default: nil
    }
  }
}
