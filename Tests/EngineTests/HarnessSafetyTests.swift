// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import XCTest

final class HarnessSafetyTests: XCTestCase {
  func testRejectsBothHistoryLocationsAndTheirAliases() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let saved = root.appendingPathComponent("saved.db")
    let override = root.appendingPathComponent("override.db")
    let fixture = root.appendingPathComponent("fixture.db")
    let owner = ["HISTORY_DB": saved.path]
    for url in [saved, override, fixture] { try Data("synthetic".utf8).write(to: url) }
    for url in [saved, override] {
      let alias = url.appendingPathExtension("link")
      try FileManager.default.linkItem(at: url, to: alias)
      let symlink = url.appendingPathExtension("symlink")
      try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: url)
      for candidate in [url, alias, symlink] {
        XCTAssertTrue(
          HarnessSettings.isAppHistory(candidate.path, owner: owner, environmentPath: override.path)
        )
      }
    }
    XCTAssertFalse(
      HarnessSettings.isAppHistory(fixture.path, owner: owner, environmentPath: override.path))
    for uri in ["file:\(saved.path)", "FILE://\(saved.path)", "file:\(fixture.path)", "", "   "] {
      XCTAssertTrue(
        HarnessSettings.isAppHistory(uri, owner: owner, environmentPath: override.path),
        "SQLite URI or blank path must be refused: \(uri)")
    }
  }

  func testRejectsEmptyAndDuplicateArms() throws {
    for names in ["baseline,baseline", "", ","] {
      XCTAssertThrowsError(try HarnessOptions.parse(["--rest", "--arms", names]))
    }
    XCTAssertThrowsError(try HarnessOptions.validateArms([]))
    XCTAssertNoThrow(try HarnessOptions.parse(["--rest", "--arms", "baseline,control"]))
  }
}
