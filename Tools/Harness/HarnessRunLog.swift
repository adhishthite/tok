// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// One run's rows file and console output, shared by the runners that work in parallel.
final class HarnessRunLog {
  let runId: String
  private let rows: FileHandle
  private let lock = NSLock()
  private var writtenCount = 0

  init(root: URL, prefix: String) throws {
    let runs = root.appendingPathComponent("build/harness/runs")
    try FileManager.default.createDirectory(at: runs, withIntermediateDirectories: true)
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyyMMdd-HHmmss"
    runId = "\(prefix)-" + formatter.string(from: Date())
    let url = runs.appendingPathComponent("\(runId).jsonl")
    FileManager.default.createFile(atPath: url.path, contents: nil)
    rows = try FileHandle(forWritingTo: url)
  }

  var written: Int {
    lock.lock()
    defer { lock.unlock() }
    return writtenCount
  }

  func write(_ row: some Encodable, total: Int) {
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    encoder.outputFormatting = [.sortedKeys]
    guard let data = try? encoder.encode(row) else { return }
    lock.lock()
    rows.write(data + Data("\n".utf8))
    writtenCount += 1
    let count = writtenCount
    lock.unlock()
    if count % 25 == 0 || count == total { report("\(count)/\(total) turns") }
  }

  func report(_ line: String) {
    lock.lock()
    print(line)
    fflush(stdout)
    lock.unlock()
  }

  func close() { try? rows.close() }
}
