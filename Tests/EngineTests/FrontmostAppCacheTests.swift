// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AppKit
import ApplicationServices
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

  private func cache(
    application: AXFocusQuery.Reply = (.noValue, AXUIElementCreateApplication(41)),
    element: AXFocusQuery.Reply = (.noValue, nil),
    setTimeout: @escaping (AXUIElement, Float) -> AXError = { _, _ in .success },
    readFrontmost: @escaping (AXUIElement) -> AXFocusQuery.Reply = { _ in (.success, kCFBooleanTrue)
    }
  ) -> FrontmostAppCache {
    let query = AXFocusQuery(
      system: { attribute in
        if attribute == kAXFocusedApplicationAttribute { return application }
        XCTAssertEqual(attribute, kAXFocusedUIElementAttribute)
        return element
      }, setTimeout: setTimeout, readFrontmost: readFrontmost)
    return FrontmostAppCache(
      center: NotificationCenter(), initial: editor, workspaceProcess: { 41 }, query: query)
  }

  func testNoValueWithFrontmostApplicationCanPasteButCannotInsertWithoutAField() {
    let application = AXUIElementCreateApplication(41)
    let focus = cache(
      application: (.noValue, application),
      setTimeout: { target, timeout in
        XCTAssertTrue(target === application)
        XCTAssertGreaterThan(timeout, 0)
        XCTAssertLessThanOrEqual(timeout, 0.02)
        return .success
      },
      readFrontmost: { target in
        XCTAssertTrue(target === application)
        return (.success, kCFBooleanTrue)
      })
    XCTAssertEqual(focus.verifiedProcessIdentifier(timeout: 0.02, expected: 41), 41)
    XCTAssertNil(cache().verifiedDirectInsertionPID())
    XCTAssertNil(cache().verifiedProcessIdentifier(expected: 42))
    let matching = AXUIElementCreateApplication(41)
    let noField = cache(element: (.noValue, matching))
    XCTAssertEqual(noField.verifiedProcessIdentifier(), 41)
    XCTAssertNil(noField.verifiedDirectInsertionPID())
    XCTAssertEqual(cache(element: (.success, matching)).verifiedDirectInsertionPID(), 41)
  }

  func testNoValueCannotBypassAnAccessoryPanel() {
    let panel = AXUIElementCreateApplication(42)
    XCTAssertNil(cache(application: (.noValue, panel)).verifiedProcessIdentifier())
    XCTAssertNil(cache(element: (.success, panel)).verifiedProcessIdentifier())
    XCTAssertNil(cache(element: (.noValue, panel)).verifiedProcessIdentifier())
    XCTAssertNil(cache(element: (.cannotComplete, nil)).verifiedProcessIdentifier())
  }

  func testOnlyAValidFrontmostApplicationCanRecoverNoValue() {
    for reply: AXFocusQuery.Reply in [
      (.noValue, nil), (.noValue, kCFBooleanTrue), (.success, nil),
      (.apiDisabled, AXUIElementCreateApplication(41)),
      (.cannotComplete, AXUIElementCreateApplication(41)),
    ] {
      let focus = cache(
        application: reply,
        readFrontmost: { _ in
          XCTFail("No application query should run")
          return (.success, kCFBooleanTrue)
        })
      XCTAssertNil(focus.verifiedProcessIdentifier())
    }
    for reply: AXFocusQuery.Reply in [
      (.success, kCFBooleanFalse), (.success, nil), (.success, NSNumber(value: 1)),
      (.apiDisabled, kCFBooleanTrue), (.cannotComplete, nil),
    ] {
      XCTAssertNil(cache(readFrontmost: { _ in reply }).verifiedProcessIdentifier())
    }
  }

  func testNoValueRejectsFailedTimeoutSetupAndLateFrontmostReply() {
    let failed = cache(
      setTimeout: { _, _ in .cannotComplete },
      readFrontmost: { _ in
        XCTFail("An unbounded query must not run")
        return (.success, kCFBooleanTrue)
      })
    XCTAssertNil(failed.verifiedProcessIdentifier())
    let late = cache(readFrontmost: { _ in
      Thread.sleep(forTimeInterval: 0.005)
      return (.success, kCFBooleanTrue)
    })
    XCTAssertNil(late.verifiedProcessIdentifier(timeout: 0.001))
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
