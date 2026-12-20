// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

struct ReplacementRule: Sendable {
  let (wrong, right): (String, String)
}

enum ReplacementLimitError: Error {
  case budgetExceeded
}

enum ReplacementEngine {
  struct CompiledRule: Sendable {
    let regex: NSRegularExpression
    let (wrong, right): (String, String)
  }
  /// Sorted longest-first and compiled once at config load so paste-path `apply()` skips setup.
  static func compile(_ rules: [ReplacementRule]) -> [CompiledRule] {
    rules.sorted(by: { $0.wrong.count > $1.wrong.count }).compactMap { rule in
      guard !rule.wrong.isEmpty else { return nil }
      // Lookarounds instead of \b so rules starting/ending with punctuation ("e.g.", "c++") match.
      let pattern = "(?<![\\w])\(NSRegularExpression.escapedPattern(for: rule.wrong))(?![\\w])"
      guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
      else { return nil }
      return CompiledRule(regex: regex, wrong: rule.wrong, right: rule.right)
    }
  }
  static func apply(
    _ text: String, compiled: [CompiledRule], maximumOutputUTF16: Int = 1_000_000,
    maximumMatches: Int = 10_000, maximumScannedUTF16: Int = 16_000_000
  ) throws -> String {
    guard !compiled.isEmpty, !text.isEmpty else { return text }
    guard maximumOutputUTF16 >= 0, maximumMatches >= 0, maximumScannedUTF16 >= 0,
      (text as NSString).length <= maximumOutputUTF16
    else { throw ReplacementLimitError.budgetExceeded }
    var result = text
    var (matchesLeft, scanLeft) = (maximumMatches, maximumScannedUTF16)
    for rule in compiled {
      let ns = result as NSString
      guard ns.length <= scanLeft else { throw ReplacementLimitError.budgetExceeded }
      scanLeft -= ns.length
      let output = NSMutableString()
      var (cursor, projectedLength, rejected) = (0, ns.length, false)
      rule.regex.enumerateMatches(in: result, range: NSRange(location: 0, length: ns.length)) {
        match, _, stop in
        guard let match else { return }
        guard matchesLeft > 0 else {
          (rejected, stop.pointee) = (true, true)
          return
        }
        matchesLeft -= 1
        let original = ns.substring(with: match.range)
        let replacement = propagateCase(from: original, to: rule.right, wrong: rule.wrong)
        let length = (replacement as NSString).length
        let retained = projectedLength - match.range.length
        guard length <= maximumOutputUTF16 - retained else {
          (rejected, stop.pointee) = (true, true)
          return
        }
        projectedLength = retained + length
        output.append(
          ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor)))
        output.append(replacement)
        cursor = NSMaxRange(match.range)
      }
      guard !rejected else { throw ReplacementLimitError.budgetExceeded }
      if cursor > 0 {
        output.append(ns.substring(from: cursor))
        result = output as String
      }
    }
    return result
  }
  /// Preserves explicit casing on either side (e.g. "gRPC", "NPM" -> "npm"); otherwise
  /// mirrors ALL-CAPS or initial-capital casing from the matched text.
  static func propagateCase(from original: String, to replacement: String, wrong: String = "")
    -> String
  {
    let hasExplicitCasing =
      replacement.contains(where: \.isUppercase) || wrong.contains(where: \.isUppercase)
      || (!wrong.isEmpty && wrong.lowercased() == replacement.lowercased())
    if hasExplicitCasing { return replacement }
    if original == original.uppercased(), original.count > 1 { return replacement.uppercased() }
    if original.first?.isUppercase == true {
      return replacement.prefix(1).uppercased() + replacement.dropFirst()
    }
    return replacement
  }
}
