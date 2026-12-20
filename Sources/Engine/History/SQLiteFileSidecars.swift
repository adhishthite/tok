// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// A WAL is tied to the database that created it. SQLite can leave the old
/// sidecars at the original path when its open database is unlinked or replaced.
struct SQLiteFileSidecars {
  private let files: [(url: URL, identity: SQLiteFileIdentity)]

  init(path: String) {
    files = ["-wal", "-shm"].compactMap { suffix in
      let url = URL(fileURLWithPath: path + suffix)
      return SQLiteFileIdentity(url: url).map { (url, $0) }
    }
  }

  /// Removes only sidecars still matching the previous connection's files.
  /// A replacement may already have installed its own sidecars at these paths.
  func removeIfUnchanged() throws {
    for (url, identity) in files where SQLiteFileIdentity(url: url) == identity {
      do {
        try FileManager.default.removeItem(at: url)
      } catch let error as CocoaError where error.code == .fileNoSuchFile {
        continue
      }
    }
  }
}
