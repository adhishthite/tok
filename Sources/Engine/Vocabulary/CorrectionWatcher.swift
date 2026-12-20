// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AppKit
import ApplicationServices
import Foundation

final class CorrectionWatcher {
  struct Pair {
    let (wrong, right): (String, String)
  }
  let history: HistoryStore?
  private let delayMs: Int
  let vocabSet: Set<String>
  // Main-thread-only. Bumping invalidates any armed read-back when a new capture starts.
  var generation = 0
  let worker = DispatchQueue(label: "com.adhishthite.tok.corrections", qos: .utility)
  init(config: EngineConfiguration, history: HistoryStore?) {
    self.history = history
    self.delayMs = config.learnDelayMs
    self.vocabSet = Set(config.customVocabulary.map { $0.lowercased() })
  }
  func arm(pastedText: String, targetPid: pid_t, appName: String) {
    generation += 1
    let gen = generation
    DispatchQueue.main.asyncAfter(deadline: .now() + Double(delayMs) / 1000.0) { [weak self] in
      self?.fire(gen: gen, pastedText: pastedText, targetPid: targetPid, appName: appName)
    }
  }
  func cancelPending() { generation += 1 }
  private func fire(gen: Int, pastedText: String, targetPid: pid_t, appName: String) {
    guard active(gen, targetPid) else { return }
    worker.async { [weak self] in
      guard let self else { return }
      // Only the extracted pairs cross back to main; the field text is never retained or logged.
      guard let field = Self.focusedFieldValue(pid: targetPid) else { return }
      let pairs = Self.extractCorrections(pasted: pastedText, field: field, vocabSet: self.vocabSet)
      DispatchQueue.main.async { [weak self] in
        guard let self, self.active(gen, targetPid) else { return }
        for p in pairs {
          self.history?.recordCorrection(wrong: p.wrong, right: p.right, appName: appName)
        }
        if !pairs.isEmpty { Log.info("LEARN", "Observed \(pairs.count) typed corrections.") }
      }
    }
  }
  private func active(_ gen: Int, _ pid: pid_t) -> Bool {
    gen == generation && !SecureInputMonitor.isActive
      && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
  }
  private static func focusedFieldValue(pid: pid_t) -> String? {
    let appElement = AXUIElementCreateApplication(pid)
    let deadline = ProcessInfo.processInfo.systemUptime + 0.05
    AXUIElementSetMessagingTimeout(appElement, 0.05)
    var focusedRef: CFTypeRef?
    guard
      AXUIElementCopyAttributeValue(
        appElement, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
      let focusedAny = focusedRef, CFGetTypeID(focusedAny) == AXUIElementGetTypeID()
    else { return nil }
    let focused = focusedAny as! AXUIElement
    let remaining = deadline - ProcessInfo.processInfo.systemUptime
    guard remaining > 0.002 else { return nil }
    AXUIElementSetMessagingTimeout(focused, Float(remaining))
    var valueRef: CFTypeRef?
    guard
      AXUIElementCopyAttributeValue(focused, kAXValueAttribute as CFString, &valueRef) == .success,
      let value = valueRef as? String, !value.isEmpty
    else { return nil }
    return value
  }
  static func extractCorrections(pasted: String, field: String, vocabSet: Set<String>) -> [Pair] {
    guard pasted.utf8.count <= 16000, field.utf8.count <= 500000 else { return [] }
    let pastedTokens = tokenize(pasted)
    let fieldTokens = tokenize(field)
    guard !pastedTokens.isEmpty, !fieldTokens.isEmpty, pastedTokens.count <= 512,
      fieldTokens.count <= 50000
    else { return [] }
    let window = bestWindow(pasted: pastedTokens, field: fieldTokens)
    var pairs: [Pair] = []
    for (a, b) in substitutions(from: pastedTokens, to: window) {
      let (wrong, right) = (strip(a), strip(b))
      let (from, to) = (wrong.lowercased(), right.lowercased())
      guard wrong.count >= 3, right.count >= 3, from != to,
        !stopwords.contains(from), !stopwords.contains(to),
        right.first?.isUppercase == true || vocabSet.contains(to),
        levenshtein(from, to) <= max(2, 6 * max(wrong.count, right.count) / 10)
      else { continue }
      pairs.append(.init(wrong: wrong, right: right))
      if pairs.count == 3 { break }
    }
    return pairs
  }
  private static func tokenize(_ text: String) -> [String] {
    text.split { $0.isWhitespace || $0.isNewline }.map(String.init)
  }
  private static let surroundingPunctuation = CharacterSet(
    charactersIn: ".,!?;:\"'()[]{}<>«»\u{2018}\u{2019}\u{201C}\u{201D}")
  private static func strip(_ token: String) -> String {
    token.trimmingCharacters(in: surroundingPunctuation)
  }
  static func bestWindow(pasted: [String], field: [String]) -> [String] {
    if pasted.count <= 4 && field.count == pasted.count { return field }
    let n = min(pasted.count, field.count)
    let target = Set(pasted.map { strip($0).lowercased() }.filter { !$0.isEmpty })
    guard n > 0, !target.isEmpty else { return [] }
    let normalized = field.map { strip($0).lowercased() }
    var counts: [String: Int] = [:]
    var (intersection, bestStart, bestScore) = (0, 0, 0.0)
    func update(_ word: String, by delta: Int) {
      guard !word.isEmpty else { return }
      let count = counts[word, default: 0] + delta
      counts[word] = count == 0 ? nil : count
      if delta > 0 ? count == 1 : count == 0, target.contains(word) { intersection += delta }
    }
    for end in field.indices {
      update(normalized[end], by: 1)
      let start = end + 1 - n
      guard start >= 0 else { continue }
      if start > 0 { update(normalized[start - 1], by: -1) }
      let score = Double(intersection) / Double(target.count + counts.count - intersection)
      if score > bestScore { (bestScore, bestStart) = (score, start) }
      if score == 1 { break }
    }
    return bestScore >= 0.5 ? Array(field[bestStart..<bestStart + n]) : []
  }
  private static func substitutions(from a: [String], to b: [String]) -> [(String, String)] {
    let (n, m) = (a.count, b.count)
    var lcs = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
    for i in a.indices.reversed() {
      for j in b.indices.reversed() {
        lcs[i][j] = a[i] == b[j] ? lcs[i + 1][j + 1] + 1 : max(lcs[i + 1][j], lcs[i][j + 1])
      }
    }
    var result: [(String, String)] = []
    var (i, j) = (0, 0)
    while i < n && j < m {
      let (start, other) = (i, j)
      while i < n && j < m && a[i] != b[j] {
        if lcs[i][j + 1] >= lcs[i + 1][j] { j += 1 } else { i += 1 }
      }
      if i == n || j == m { (i, j) = (n, m) }
      if i - start == j - other && i - start <= 3 {
        result.append(contentsOf: zip(a[start..<i], b[other..<j]))
      }
      (i, j) = (i + 1, j + 1)
    }
    return result
  }
  private static func levenshtein(_ a: String, _ b: String) -> Int {
    let (ca, cb) = (Array(a), Array(b))
    if ca.isEmpty { return cb.count }
    if cb.isEmpty { return ca.count }
    var prev = Array(0...cb.count)
    var curr = [Int](repeating: 0, count: cb.count + 1)
    for i in 1...ca.count {
      curr[0] = i
      for j in 1...cb.count {
        let cost = ca[i - 1] == cb[j - 1] ? 0 : 1
        curr[j] = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
      }
      swap(&prev, &curr)
    }
    return prev[cb.count]
  }
  private static let stopwords: Set<String> = [
    "the", "and", "but", "for", "not", "you", "your", "are", "was", "were", "have", "has",
    "had", "this", "that", "these", "those", "with", "from", "into", "will", "would",
    "can", "could", "should", "just", "like", "what", "when", "where", "which", "who",
    "how", "all", "any", "some", "there", "here", "then", "than", "them", "they", "its",
    "it's", "out", "about", "over", "under", "also", "very", "more", "most", "our",
  ]
}
