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

  public static let defaultAnalyzeModel = "gemini-3.7-flash"
  public static let fallbackAnalyzeModel = "gemini-helium"
  public static let recommendedLiveModel = "gemini-transcribe-live-1"
  public static let recommendedRESTModel = "gemini-transcribe-1"

  public static let entries: [Entry] = [
    Entry(recommendedLiveModel, .transcribeLive, input: 2.50, output: 15.00),
    Entry(recommendedRESTModel, .transcribeRest, input: 1.25, output: 7.50),
    Entry(fallbackAnalyzeModel, .generalRest, input: 1.50, output: 7.50),
    Entry("gemini-4-hydrogen", .generalRest, input: 1.50, output: 7.50),
    Entry("gemini-3.5-transcribe-live", .transcribeLive, input: 3.50, output: 21.00),
    Entry("gemini-3.5-flash-lite", .generalRest, input: 0.30, output: 2.50),
    Entry("gemini-3.8-flash", .generalRest, input: 1.50, output: 7.50),
  ]
}
