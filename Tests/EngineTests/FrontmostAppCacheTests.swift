// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AppKit
import XCTest

@testable import TokEngine

final class FrontmostAppCacheTests: XCTestCase {
  private let editor = FrontmostApp(
    processIdentifier: 41, name: "Editor", bundleIdentifier: "fixture.editor")

  private func makeCache(
    center: NotificationCenter = NotificationCenter(), focused: pid_t?, regular: Bool = true
  ) -> FrontmostAppCache {
    FrontmostAppCache(
      center: center, initial: editor, focusedProcess: { focused }, isRegularApp: { _ in regular })
  }

  func testAnActivationReplacesTheCachedApp() {
    let center = NotificationCenter()
    let cache = makeCache(center: center, focused: nil)
    XCTAssertEqual(cache.current, editor)
    center.post(name: NSWorkspace.didActivateApplicationNotification, object: nil)
    XCTAssertEqual(cache.current, editor, "a notification without an app changes nothing")
    center.post(
      name: NSWorkspace.didActivateApplicationNotification, object: nil,
      userInfo: [NSWorkspace.applicationUserInfoKey: NSRunningApplication.current])
    XCTAssertEqual(cache.current, FrontmostApp(.current))
  }

  func testTheLiveAnswerBeatsTheCacheUnlessItIsMissingOrAPanel() {
    XCTAssertEqual(makeCache(focused: 42).verifiedProcessIdentifier(), 42)
    XCTAssertEqual(makeCache(focused: nil).verifiedProcessIdentifier(), 41)
    XCTAssertEqual(makeCache(focused: 42, regular: false).verifiedProcessIdentifier(), 41)
  }

  func testTheAnswerDoesNotNeedMain() {
    let cache = makeCache(focused: 42)
    let answered = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
      if cache.verifiedProcessIdentifier() == 42, cache.current != nil { answered.signal() }
    }
    // Main is blocked here for the whole query.
    XCTAssertEqual(answered.wait(timeout: .now() + 5), .success)
  }

  func testTheTurnPipelineNeverWaitsForMain() throws {
    let source = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("Sources/Engine/Turn/DictationEngine.swift")
    XCTAssertFalse(try String(contentsOf: source, encoding: .utf8).contains("main.sync"))
  }
}
