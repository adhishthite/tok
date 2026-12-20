// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

public enum GeminiEndpoint {
  private static let host = "generativelanguage.googleapis.com"
  private static let models = "https://\(host)/v1beta/models"

  public static func isValidModelID(_ model: String) -> Bool {
    let bytes = model.utf8
    return (1...128).contains(bytes.count) && model != "." && !model.contains("..")
      && bytes.allSatisfy {
        switch $0 {
        case 65...90, 97...122, 48...57, 46, 95, 45: true
        default: false
        }
      }
  }

  public static func modelURL(for model: String) -> URL? {
    guard isValidModelID(model) else { return nil }
    return URL(string: "\(models)/\(model)")
  }

  public static func generateContentURL(for model: String) -> URL? {
    guard isValidModelID(model) else { return nil }
    return URL(string: "\(models)/\(model):generateContent")
  }

  public static let bidiGenerateContentURL = URL(
    string:
      "wss://\(host)/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
  )!

  static let modelListURL = URL(string: "\(models)?pageSize=1")!
}
