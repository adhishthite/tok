// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AppKit
import XCTest

@testable import TokEngine

final class FrontmostAppCacheTests: XCTestCase {
  private let editor = FrontmostApp(
    processIdentifier: 41, name: "Editor", bundleIdentifier: "fixture.editor")

  func testAnActivationReplacesTheCachedApp() {
    let center = NotificationCenter()
    let cache = FrontmostAppCache(center: center, initial: editor)
    XCTAssertEqual(cache.current, editor)
    center.post(name: NSWorkspace.didActivateApplicationNotification, object: nil)
    XCTAssertEqual(cache.current, editor, "a notification without an app changes nothing")
    center.post(
      name: NSWorkspace.didActivateApplicationNotification, object: nil,
      userInfo: [NSWorkspace.applicationUserInfoKey: NSRunningApplication.current])
    XCTAssertEqual(cache.current, FrontmostApp(.current))
  }

  func testRequiresAgreementWithTheLiveKeyboardFocus() {
    for focused: pid_t? in [nil, 42, 41] {
      let focus = FrontmostAppCache(
        center: NotificationCenter(), initial: editor, focusedProcess: { focused },
        workspaceProcess: { 41 })
      XCTAssertEqual(focus.verifiedProcessIdentifier(), focused == 41 ? 41 : nil)
    }
  }

  func testTheAnswerDoesNotNeedMain() {
    let focus = FrontmostAppCache(
      center: NotificationCenter(), initial: editor, focusedProcess: { 42 },
      workspaceProcess: { 42 })
    let answered = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
      if focus.verifiedProcessIdentifier() == 42 { answered.signal() }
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
