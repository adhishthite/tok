// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

public enum ModelCapabilities {
  public static func isDedicatedSTT(_ model: String) -> Bool {
    switch model {
    case "gemini-transcribe-live-1", "gemini-3.5-transcribe-live",
      "gemini-transcribe-1", "gemini-3.5-transcribe":
      true
    default:
      false
    }
  }

  public static func isGemini4Family(_ model: String) -> Bool {
    switch model {
    case "gemini-helium", "gemini-4-hydrogen", "gemini-4-neon", "gemini-4-carbon": true
    default: false
    }
  }

  public static func supportsCacheControl(_ model: String) -> Bool {
    isGemini4Family(model)
  }

  public static func supportedThinkingLevels(_ model: String) -> [String] {
    switch model {
    case "gemini-helium": ["MINIMAL", "LOW", "MEDIUM", "HIGH", "XHIGH"]
    case "gemini-4-hydrogen", "gemini-4-neon": ["LOW", "MEDIUM", "HIGH", "XHIGH"]
    case "gemini-4-carbon": ["LOW", "MEDIUM", "HIGH"]
    case "gemini-3.5-flash-lite": ["MINIMAL", "LOW", "MEDIUM", "HIGH"]
    default: []
    }
  }

  public static func defaultCleanupThinkingLevel(_ model: String) -> String? {
    supportedThinkingLevels(model).first
  }

  public static func defaultAnalyzeThinkingLevel(_ model: String) -> String? {
    supportedThinkingLevels(model).contains("LOW") ? "LOW" : nil
  }

  public static func recommendedMaxOutputTokens(_ model: String) -> Int {
    isGemini4Family(model) ? 32_768 : 8192
  }

  public static func allowsCleanupAndAnalysis(_ model: String) -> Bool {
    !isDedicatedSTT(model)
  }
}
