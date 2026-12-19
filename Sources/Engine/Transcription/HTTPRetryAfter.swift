// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

enum HTTPRetryAfter {
  static func delay(_ header: String, now: Date) -> TimeInterval? {
    let value = header.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
    guard !value.isEmpty else { return nil }
    if value.utf8.allSatisfy({ (48...57).contains($0) }) {
      // Overflow still represents a wait longer than our retry budget.
      return Double(value) ?? .infinity
    }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.isLenient = false
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
    if let date = formatter.date(from: value) { return max(0, date.timeIntervalSince(now)) }

    // RFC 850 uses a two-digit year and a moving century window ending 50 years from now.
    let calendar = formatter.calendar!
    formatter.twoDigitStartDate = calendar.date(byAdding: .year, value: -50, to: now)
    formatter.dateFormat = "EEEE, dd-MMM-yy HH:mm:ss 'GMT'"
    if let date = formatter.date(from: value) { return max(0, date.timeIntervalSince(now)) }

    formatter.dateFormat = "EEE MMM d HH:mm:ss yyyy"
    let asctime = value.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ")
    return formatter.date(from: asctime).map { max(0, $0.timeIntervalSince(now)) }
  }
}
