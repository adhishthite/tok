// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AppKit
import XCTest

@testable import TokEngine

final class FrontmostAppCacheTests: XCTestCase {
  private let editor = FrontmostApp(
    processIdentifier: 41, name: "Editor", bundleIdentifier: "fixture.editor")

  private func makeCache(
    center: NotificationCenter = NotificationCenter(), focused: pid_t?
  ) -> FrontmostAppCache {
    FrontmostAppCache(
      center: center, initial: editor, focusedProcess: { focused }, workspaceProcess: { 41 })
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

  func testAccessoryPanelOverTheActiveEditorFailsClosed() {
    // A launcher can take keyboard focus without changing the workspace's frontmost app.
    let cache = makeCache(focused: 42)
    XCTAssertEqual(cache.current, editor)
    XCTAssertNil(cache.verifiedProcessIdentifier())
  }

  func testMissingAXFocusFailsClosed() {
    XCTAssertNil(makeCache(focused: nil).verifiedProcessIdentifier())
    XCTAssertNil(makeCache(focused: 0).verifiedProcessIdentifier())
    XCTAssertNil(makeCache(focused: 41).verifiedProcessIdentifier(timeout: 0))
  }

  func testLateFocusReplyFailsClosed() {
    let cache = FrontmostAppCache(
      center: NotificationCenter(), initial: editor,
      focusedProcess: {
        Thread.sleep(forTimeInterval: 0.005)
        return 41
      }, workspaceProcess: { 41 })
    XCTAssertNil(cache.verifiedProcessIdentifier(timeout: 0.001))
    XCTAssertEqual(FrontmostAppCache.queryTimeout, 0.05)
  }

  func testRequiresAgreementWithTheLiveKeyboardFocus() {
    for focused: pid_t? in [nil, 42, 41] {
      let focus = FrontmostAppCache(
        center: NotificationCenter(), initial: editor, focusedProcess: { focused },
        workspaceProcess: { 41 })
      XCTAssertEqual(focus.verifiedProcessIdentifier(), focused == 41 ? 41 : nil)
    }
  }

  func testDirectInsertionRequiresSystemWideElementOwnership() {
    let helperHosted = FrontmostAppCache(
      center: NotificationCenter(), initial: editor,
      focusedProcess: { 41 }, focusedElementProcess: { 99 }, workspaceProcess: { 41 })
    XCTAssertEqual(helperHosted.verifiedProcessIdentifier(), 41)
    XCTAssertNil(helperHosted.verifiedDirectInsertionPID())

    let noElement = FrontmostAppCache(
      center: NotificationCenter(), initial: editor,
      focusedProcess: { 41 }, focusedElementProcess: { nil }, workspaceProcess: { 41 })
    XCTAssertEqual(noElement.verifiedProcessIdentifier(), 41)
    XCTAssertNil(noElement.verifiedDirectInsertionPID())

    let directMatch = FrontmostAppCache(
      center: NotificationCenter(), initial: editor,
      focusedProcess: { 41 }, focusedElementProcess: { 41 }, workspaceProcess: { 41 })
    XCTAssertEqual(directMatch.verifiedDirectInsertionPID(), 41)
  }

  func testTheAnswerDoesNotNeedMain() {
    let cache = FrontmostAppCache(
      center: NotificationCenter(), initial: editor, focusedProcess: { 42 },
      workspaceProcess: { 42 })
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
