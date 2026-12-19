// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation

/// Identifies a SQLite database file on disk by POSIX device and inode numbers.
/// Comparing identities detects unlink or rename replacement at the same path.
struct SQLiteFileIdentity: Equatable, Sendable {
  let device: dev_t
  let inode: ino_t

  init(device: dev_t, inode: ino_t) {
    self.device = device
    self.inode = inode
  }

  /// Reads `(st_dev, st_ino)` for `path` via `Darwin.stat`.
  /// Returns nil when the file does not exist or cannot be inspected.
  init?(path: String) {
    var info = Darwin.stat()
    guard stat(path, &info) == 0 else { return nil }
    self.device = info.st_dev
    self.inode = info.st_ino
  }

  /// Reads `(st_dev, st_ino)` for a file URL.
  /// Returns nil for non-file URLs or files that cannot be inspected.
  init?(url: URL) {
    guard url.isFileURL else { return nil }
    self.init(path: url.path)
  }
}
