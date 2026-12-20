// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

enum ClipboardSnapshotPolicy {
  /// Maximum total bytes retained across all items and flavors in a clipboard snapshot.
  static let defaultMaxSnapshotBytes = 5 * 1024 * 1024

  private static let knownPromisedFileTypes: Set<String> = [
    "com.apple.pasteboard.promised-file-content-type",
    "com.apple.pasteboard.promised-file-url",
    "com.apple.pasteboard.promised-suggested-file-name",
    "com.apple.nsfilepromiseitemmetadata",
    "nsfilespromisepboardtype",
    "com.apple.pasteboard.file-promise",
    "com.apple.file-promise",
    "public.file-promise",
  ]

  static func isPromisedFileFlavor(_ rawType: String) -> Bool {
    let lower = rawType.lowercased()
    if knownPromisedFileTypes.contains(lower) {
      return true
    }
    if lower.contains("promised-file") || lower.contains("file-promise")
      || lower.contains("filepromise") || lower.contains("nsfilepromise")
      || lower.contains("nsfilespromisepboardtype")
    {
      return true
    }
    if lower.contains("file-url") && lower.contains("promise") {
      return true
    }
    if lower.contains("file") && lower.contains("promise") {
      return true
    }
    return false
  }

  /// Captures a complete clipboard snapshot or skips the entire snapshot.
  /// Promised file flavors are checked across all items before any data read is attempted.
  static func capture(
    itemTypes: [[String]],
    maxBytes: Int = defaultMaxSnapshotBytes,
    readData: (_ itemIndex: Int, _ type: String) -> Data?
  ) -> Outcome<[[Representation]]> {
    guard !itemTypes.isEmpty else { return .empty }
    let limit = max(0, maxBytes)
    var totalFlavorCount = 0

    for types in itemTypes {
      for rawType in types {
        if isPromisedFileFlavor(rawType) {
          return .skipped(reason: .promisedFileFlavor)
        }
        totalFlavorCount += 1
      }
    }

    guard totalFlavorCount > 0 else { return .empty }
    guard itemTypes.allSatisfy({ !$0.isEmpty }) else {
      return .skipped(reason: .unreadableRepresentation)
    }

    var retainedBytes = 0
    var capturedItems: [[Representation]] = []
    capturedItems.reserveCapacity(itemTypes.count)

    for (itemIndex, types) in itemTypes.enumerated() {
      var representations: [Representation] = []
      representations.reserveCapacity(types.count)
      for rawType in types {
        guard let data = readData(itemIndex, rawType) else {
          return .skipped(reason: .unreadableRepresentation)
        }
        guard data.count <= limit - retainedBytes else {
          return .skipped(reason: .sizeLimitExceeded)
        }
        retainedBytes += data.count
        representations.append(Representation(type: rawType, data: data))
      }
      capturedItems.append(representations)
    }

    return .captured(capturedItems)
  }
}
