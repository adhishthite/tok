// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

enum ClipboardSnapshotPolicy {
  typealias Saved = Outcome<[[Representation]]>
  static let defaultMaxSnapshotBytes = 5 * 1024 * 1024
  struct Representation: Equatable {
    let type: String
    let data: Data
  }
  enum SkipReason: String {
    case promisedFileFlavor = "promised_file_flavor"
    case sizeLimitExceeded = "size_limit_exceeded"
    case unreadableRepresentation = "unreadable_representation"
  }
  enum Outcome<Snapshot> {
    case captured(Snapshot)
    case empty
    case skipped(reason: SkipReason)
    var isRestorable: Bool {
      if case .skipped = self { return false }
      return true
    }
    var isCacheable: Bool {
      if case .skipped(reason: .unreadableRepresentation) = self { return false }
      return true
    }
  }
  static func isPromisedFileFlavor(_ rawType: String) -> Bool {
    let type = rawType.lowercased()
    return type.contains("file") && type.contains("promise")
  }
  static func capture(
    itemTypes: [[String]], maxBytes: Int = defaultMaxSnapshotBytes,
    readData: (Int, String) -> Data?
  ) -> Saved {
    // Reject promises across the whole board before asking any owner for data.
    if itemTypes.joined().contains(where: isPromisedFileFlavor) {
      return .skipped(reason: .promisedFileFlavor)
    }
    if itemTypes.allSatisfy(\.isEmpty) { return .empty }
    let unreadable = Saved.skipped(reason: .unreadableRepresentation)
    if itemTypes.contains(where: \.isEmpty) { return unreadable }
    var remaining = max(0, maxBytes)
    var items: [[Representation]] = []
    for (index, types) in itemTypes.enumerated() {
      var item: [Representation] = []
      for type in types {
        guard let data = readData(index, type) else { return unreadable }
        guard data.count <= remaining else { return .skipped(reason: .sizeLimitExceeded) }
        remaining -= data.count
        item.append(Representation(type: type, data: data))
      }
      items.append(item)
    }
    return .captured(items)
  }
}
extension ClipboardSnapshotPolicy.Outcome: Equatable where Snapshot: Equatable {}
