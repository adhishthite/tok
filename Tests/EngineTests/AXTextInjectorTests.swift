// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import ApplicationServices
import Foundation
import XCTest

@testable import TokEngine

extension FakeAXProvider {
  @TaskLocal static var subroleResult: AXTextInjector.ProbeResult<String> = .error(.noValue)

  func subrole(of element: AXUIElement) -> AXTextInjector.ProbeResult<String> {
    calls.append("subrole")
    return Self.subroleResult
  }
}

final class AXTextInjectorTests: XCTestCase {
  func testDenyListContainsExpectedExactIDsAndPrefixesAndSkipsProvider() {
    let expectedExactIDs: [String] = [
      // Terminals (7)
      "com.apple.terminal",
      "com.googlecode.iterm2",
      "dev.warp.warp-stable",
      "net.kovidgoyal.kitty",
      "com.github.wez.wezterm",
      "org.alacritty",
      "com.mitchellh.ghostty",
      // Browsers (6)
      "com.apple.safari",
      "com.google.chrome",
      "com.brave.browser",
      "company.thebrowser.browser",
      "org.mozilla.firefox",
      "com.microsoft.edgemac",
      // Electron apps (4)
      "com.tinyspeck.slackmacgap",
      "com.hnc.discord",
      "notion.id",
      "md.obsidian",
      // IDEs and code editors (5)
      "com.apple.dt.xcode",
      "com.microsoft.vscode",
      "com.microsoft.vscodeinsiders",
      "com.todesktop.230313mzl4w4u92",
      "dev.zed.zed",
    ]
    let expectedPrefixes = [
      "com.jetbrains.",
      "com.google.chrome.",
      "org.chromium.",
      "com.electron.",
    ]

    XCTAssertEqual(AXTextInjector.excludedBundleIDs.count, 22)
    XCTAssertEqual(AXTextInjector.excludedBundleIDPrefixes.count, 4)
    XCTAssertEqual(AXTextInjector.excludedBundleIDs, Set(expectedExactIDs))
    XCTAssertEqual(AXTextInjector.excludedBundleIDPrefixes, expectedPrefixes)

    for exact in expectedExactIDs {
      for prefix in expectedPrefixes {
        XCTAssertFalse(
          exact.hasPrefix(prefix), "exact ID \(exact) overlaps prefix \(prefix)")
      }
    }

    let prefixSamples = [
      "com.jetbrains.intellij",
      "com.google.chrome.beta",
      "org.chromium.Chromium",
      "com.electron.example-app",
    ]

    for bundleID in expectedExactIDs + prefixSamples {
      let provider = FakeAXProvider()
      var clockReads = 0
      let injector = AXTextInjector(
        provider: provider,
        now: {
          clockReads += 1
          return 1.0
        }
      )
      // Verify excluded_app is checked before empty-text, PID, clock, or AX calls.
      let outcome = injector.inject(
        text: "", targetPID: nil, bundleID: bundleID.uppercased()
      )
      XCTAssertEqual(outcome, .fallback(.excludedApp), "bundleID: \(bundleID)")
      XCTAssertEqual(AXTextInjector.FallbackReason.excludedApp.label, "excluded_app")
      XCTAssertTrue(provider.calls.isEmpty, "excluded app must not call AX: \(bundleID)")
      XCTAssertEqual(clockReads, 0, "excluded app must not read clock: \(bundleID)")
    }
  }

  func testPreparedTargetVerifiesFocusAndWritesOnceWithoutRepeatingEligibility() throws {
    let provider = FakeAXProvider()
    let injector = AXTextInjector(provider: provider)
    let app = "com.apple.Notes"
    let target = try XCTUnwrap(injector.prepareTarget(targetPID: 4242, bundleID: app))
    XCTAssertTrue(provider.writtenTexts.isEmpty)
    provider.calls.removeAll()
    let result = injector.inject(text: "text", targetPID: 4242, bundleID: app, prepared: target)
    XCTAssertEqual(result, .inserted)
    XCTAssertEqual(provider.writtenTexts, ["text"])
    XCTAssertEqual(
      provider.calls,
      [
        "appElement", "setMessagingTimeout", "focusedElement", "setMessagingTimeout", "subrole",
        "frontmostPID", "setMessagingTimeout", "setSelectedText",
      ])
  }

  func testPreparedTargetRejectsStaleFieldOrProcessAndHonorsBudget() throws {
    let provider = FakeAXProvider()
    var now = 0.0
    let injector = AXTextInjector(provider: provider, now: { now })
    XCTAssertNil(injector.prepareTarget(targetPID: 4242, bundleID: "com.apple.Terminal"))
    XCTAssertNil(injector.prepareTarget(targetPID: nil, bundleID: nil))
    XCTAssertTrue(provider.calls.isEmpty)
    let target = try XCTUnwrap(injector.prepareTarget(targetPID: 4242, bundleID: nil))
    func insert() -> AXTextInjector.Outcome {
      injector.inject(text: "words", targetPID: 4242, bundleID: nil, prepared: target)
    }
    provider.focusedResult = .value(AXUIElementCreateSystemWide())
    XCTAssertEqual(insert(), .fallback(.targetMismatch))
    provider.focusedResult = .value(target.element)
    provider.pid = 23
    XCTAssertEqual(insert(), .fallback(.targetMismatch))
    provider.pid = 4242
    provider.onFocusedElement = { now += 0.03 }
    provider.onFrontmostPID = { _ in
      XCTAssertEqual(FrontmostAppCache.focusBudget, 0.02, accuracy: 0.0001)
      now += 0.03
    }
    XCTAssertEqual(insert(), .fallback(.deadlineExceeded))
    XCTAssertTrue(provider.writtenTexts.isEmpty)
    XCTAssertEqual(FrontmostAppCache.focusBudget, 0.05)
  }

  func testPreparedTargetRejectsBundleMismatchAndClassifiesWriteFailures() throws {
    let provider = FakeAXProvider()
    let injector = AXTextInjector(provider: provider)
    let target = try XCTUnwrap(injector.prepareTarget(targetPID: 4242, bundleID: nil))
    provider.settableResult = .value(false)
    XCTAssertEqual(
      injector.inject(text: "text", targetPID: 4242, bundleID: "changed", prepared: target),
      .fallback(.attributeNotSettable))
    for status in [AXError.cannotComplete, .invalidUIElement] {
      provider.setSelectedTextStatus = status
      let outcome = injector.inject(text: "text", targetPID: 4242, bundleID: nil, prepared: target)
      XCTAssertEqual(
        outcome,
        status == .cannotComplete
          ? .indeterminate(.cannotComplete) : .fallback(.rejected(status)))
    }
    XCTAssertEqual(provider.writtenTexts.count, 2)
  }

  func testSuccessInsertsSelectedTextAndSharesFiftyMillisecondBudget() {
    XCTAssertEqual(AXTextInjector.defaultTimeoutSeconds, 0.050, accuracy: 0.0001)
    for role in [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole] as [String] {
      let provider = FakeAXProvider()
      provider.roleResult = .value(role)
      var now: TimeInterval = 10.0

      provider.onFocusedElement = { now += 0.010 }
      provider.onRole = { now += 0.010 }
      provider.onSettable = { now += 0.010 }

      let injector = AXTextInjector(provider: provider, now: { now })
      let outcome = injector.inject(
        text: "Hello world ", targetPID: 4242, bundleID: "com.apple.TextEdit"
      )

      XCTAssertEqual(outcome, .inserted)
      XCTAssertEqual(provider.writtenTexts, ["Hello world "])
      let field = role == kAXTextFieldRole as String
      XCTAssertEqual(
        provider.calls,
        [
          "frontmostPID",
          "appElement",
          "setMessagingTimeout",
          "focusedElement",
          "pid",
          "setMessagingTimeout",
          "role",
        ] + (field ? ["setMessagingTimeout", "subrole"] : []) + [
          "setMessagingTimeout",
          "isSelectedTextSettable",
          "frontmostPID",
          "setMessagingTimeout",
          "setSelectedText",
        ]
      )
      let expected: [Float] = field ? [0.05, 0.04, 0.03, 0.03, 0.02] : [0.05, 0.04, 0.03, 0.02]
      XCTAssertEqual(provider.recordedTimeouts.count, expected.count)
      for (actual, budget) in zip(provider.recordedTimeouts, expected) {
        XCTAssertEqual(actual, budget, accuracy: 0.0001)
      }
    }
  }

  func testSecureTextFieldIsRejectedBeforeWritingEvenIfPreviouslyPrepared() throws {
    let provider = FakeAXProvider()
    let injector = AXTextInjector(provider: provider)
    let target = try XCTUnwrap(injector.prepareTarget(targetPID: 4242, bundleID: nil))
    provider.calls.removeAll()
    FakeAXProvider.$subroleResult.withValue(.value(kAXSecureTextFieldSubrole as String)) {
      for prepared in [nil, target] {
        let result = injector.inject(
          text: "text", targetPID: 4242, bundleID: nil, prepared: prepared)
        XCTAssertEqual(result, .fallback(.roleNotEditable))
      }
    }
    XCTAssertFalse(provider.calls.contains("isSelectedTextSettable"))
    XCTAssertTrue(provider.writtenTexts.isEmpty)
  }

  func testSubroleAllowsMissingValuesButRejectsFailedAndOverdueLookups() {
    let provider = FakeAXProvider()
    var now = 0.0
    let injector = AXTextInjector(provider: provider, now: { now })
    func insert() -> AXTextInjector.Outcome {
      injector.inject(text: "text", targetPID: 4242, bundleID: nil)
    }
    for error in [AXError.noValue, .attributeUnsupported] {
      FakeAXProvider.$subroleResult.withValue(.error(error)) {
        XCTAssertEqual(insert(), .inserted)
      }
    }
    FakeAXProvider.$subroleResult.withValue(.error(.cannotComplete)) {
      XCTAssertEqual(insert(), .fallback(.roleNotEditable))
    }
    FakeAXProvider.$subroleResult.withValue(.value("AXSearchField")) {
      XCTAssertEqual(insert(), .inserted)
    }
    provider.onSetMessagingTimeout = { [weak provider] _ in
      if provider?.calls.dropLast().last == "role" { now += 0.06 }
    }
    XCTAssertEqual(insert(), .fallback(.deadlineExceeded))
    XCTAssertEqual(provider.writtenTexts.count, 3)
  }

  func testPreWriteDeadlineExpirySafelyFallsBackWithoutWrite() {
    let stages: [(String, (FakeAXProvider, @escaping () -> Void) -> Void)] = [
      ("PID", { provider, expire in provider.onFrontmostPID = { _ in expire() } }),
      ("focused element", { provider, expire in provider.onFocusedElement = expire }),
      ("role", { provider, expire in provider.onRole = expire }),
      ("settable", { provider, expire in provider.onSettable = expire }),
      (
        "write timeout configuration",
        { provider, expire in
          provider.onSetMessagingTimeout = { count in if count == 5 { expire() } }
        }
      ),
    ]
    for (stage, configure) in stages {
      let provider = FakeAXProvider()
      var now: TimeInterval = 5.0
      configure(provider) { now += 0.050 }

      let injector = AXTextInjector(provider: provider, now: { now })
      let outcome = injector.inject(text: "hello", targetPID: 4242, bundleID: "com.apple.Notes")

      XCTAssertEqual(outcome, .fallback(.deadlineExceeded), "stage: \(stage)")
      XCTAssertTrue(provider.writtenTexts.isEmpty, "must not write after expiry at \(stage)")
    }
  }

  func testFocusedElementPIDMismatchAndMidCheckFocusChangeFallBackBeforeWrite() {
    let elementMismatchProvider = FakeAXProvider()
    elementMismatchProvider.elementPIDResult = .value(9999)
    let elementMismatch = AXTextInjector(provider: elementMismatchProvider).inject(
      text: "hello", targetPID: 4242, bundleID: "com.apple.Notes")
    XCTAssertEqual(elementMismatch, .fallback(.targetMismatch))
    XCTAssertFalse(elementMismatchProvider.calls.contains("role"))
    XCTAssertTrue(elementMismatchProvider.writtenTexts.isEmpty)

    let focusChangedProvider = FakeAXProvider()
    focusChangedProvider.onFrontmostPID = { callIndex in
      if callIndex == 2 {
        focusChangedProvider.pid = 7777
      }
    }
    let focusChanged = AXTextInjector(provider: focusChangedProvider).inject(
      text: "hello", targetPID: 4242, bundleID: "com.apple.Notes")
    XCTAssertEqual(focusChanged, .fallback(.targetMismatch))
    XCTAssertTrue(focusChangedProvider.writtenTexts.isEmpty)
  }

  func testMessagingTimeoutFailurePreventsSubsequentIPCAndWrite() {
    let appTimeoutProvider = FakeAXProvider()
    appTimeoutProvider.messagingTimeoutStatuses = [.invalidUIElement]
    let appOutcome = AXTextInjector(provider: appTimeoutProvider).inject(
      text: "hello", targetPID: 4242, bundleID: "com.apple.Notes")
    XCTAssertEqual(appOutcome, .fallback(.rejected(.invalidUIElement)))
    XCTAssertFalse(appTimeoutProvider.calls.contains("focusedElement"))
    XCTAssertTrue(appTimeoutProvider.writtenTexts.isEmpty)

    let writeTimeoutProvider = FakeAXProvider()
    writeTimeoutProvider.messagingTimeoutStatuses = [
      .success, .success, .success, .success, .illegalArgument,
    ]
    let writeOutcome = AXTextInjector(provider: writeTimeoutProvider).inject(
      text: "hello", targetPID: 4242, bundleID: "com.apple.Notes")
    XCTAssertEqual(writeOutcome, .fallback(.rejected(.illegalArgument)))
    XCTAssertTrue(writeTimeoutProvider.writtenTexts.isEmpty)
  }

  func testTargetMismatchNonEditableAndNonSettableFallBackBeforeWrite() {
    let mismatchProvider = FakeAXProvider()
    mismatchProvider.pid = 9999
    let mismatch = AXTextInjector(provider: mismatchProvider).inject(
      text: "hello", targetPID: 4242, bundleID: "com.apple.Notes")
    XCTAssertEqual(mismatch, .fallback(.targetMismatch))
    XCTAssertEqual(mismatchProvider.calls, ["frontmostPID"])

    let roleProvider = FakeAXProvider()
    roleProvider.roleResult = .value(kAXButtonRole as String)
    let roleOutcome = AXTextInjector(provider: roleProvider).inject(
      text: "hello", targetPID: 4242, bundleID: "com.apple.Notes")
    XCTAssertEqual(roleOutcome, .fallback(.unsupportedRole))
    XCTAssertTrue(roleProvider.writtenTexts.isEmpty)

    let settableProvider = FakeAXProvider()
    settableProvider.settableResult = .value(false)
    let settableOutcome = AXTextInjector(provider: settableProvider).inject(
      text: "hello", targetPID: 4242, bundleID: "com.apple.Notes")
    XCTAssertEqual(settableOutcome, .fallback(.attributeNotSettable))
    XCTAssertTrue(settableProvider.writtenTexts.isEmpty)
  }

  func testDeterministicRejectionErrorsAllowClipboardFallback() {
    let deterministicErrors: [AXError] = [
      .attributeUnsupported,
      .illegalArgument,
      .invalidUIElement,
      .noValue,
      .notImplemented,
      .actionUnsupported,
      .apiDisabled,
    ]
    XCTAssertEqual(AXTextInjector.deterministicRejectionErrors, Set(deterministicErrors))

    for error in deterministicErrors {
      let provider = FakeAXProvider()
      provider.setSelectedTextStatus = error
      let outcome = AXTextInjector(provider: provider).inject(
        text: "hello", targetPID: 4242, bundleID: "com.apple.Notes"
      )
      XCTAssertEqual(outcome, .fallback(.rejected(error)), "error: \(error.rawValue)")
    }
  }

  func testCannotCompleteAndUncertainPostWriteResultsAreIndeterminateWithoutFallback() {
    let cannotCompleteProvider = FakeAXProvider()
    cannotCompleteProvider.setSelectedTextStatus = .cannotComplete
    let cannotComplete = AXTextInjector(provider: cannotCompleteProvider).inject(
      text: "hello", targetPID: 4242, bundleID: "com.apple.Notes"
    )
    XCTAssertEqual(cannotComplete, .indeterminate(.cannotComplete))

    let uncertainProvider = FakeAXProvider()
    uncertainProvider.setSelectedTextStatus = .failure
    let uncertain = AXTextInjector(provider: uncertainProvider, now: { 1.0 }).inject(
      text: "hello", targetPID: 4242, bundleID: "com.apple.Notes"
    )
    XCTAssertEqual(uncertain, .indeterminate(.unexpectedError))

    let postWriteTimeoutProvider = FakeAXProvider()
    var now: TimeInterval = 2.0
    postWriteTimeoutProvider.onSetSelectedText = { now += 0.060 }
    postWriteTimeoutProvider.setSelectedTextStatus = .failure
    let postWriteTimeout = AXTextInjector(provider: postWriteTimeoutProvider, now: { now }).inject(
      text: "hello", targetPID: 4242, bundleID: "com.apple.Notes"
    )
    XCTAssertEqual(postWriteTimeout, .indeterminate(.deadlineExceeded))
  }

  func testPreWriteCannotCompleteRemainsSafeFallback() {
    let provider = FakeAXProvider()
    provider.focusedResult = .error(.cannotComplete)
    let outcome = AXTextInjector(provider: provider).inject(
      text: "hello", targetPID: 4242, bundleID: "com.apple.Notes")
    XCTAssertEqual(outcome, .fallback(.noFocusedElement))
    XCTAssertTrue(provider.writtenTexts.isEmpty)
  }

  func testSystemAXProviderBoundsEveryElementAndNeverFallsBackToTheProcessDefault() {
    var applied: [Float] = []
    let provider = SystemAXProvider(
      currentPID: { nil },
      applyTimeout: { _, seconds in
        applied.append(seconds)
        return .success
      })
    let element = provider.appElement(for: 4242)
    XCTAssertEqual(applied, [0.050], "initial element budget")
    XCTAssertEqual(provider.setMessagingTimeout(element, timeoutSeconds: 0.020), .success)
    XCTAssertEqual(provider.setMessagingTimeout(element, timeoutSeconds: 0), .success)
    XCTAssertEqual(applied, [0.050, 0.020, SystemAXProvider.minimumTimeoutSeconds])
  }

  func testSystemAXProviderUsesInjectedCurrentPIDWithoutMainSync() {
    let provider = SystemAXProvider(currentPID: { 1234 })
    let queue = DispatchQueue(label: "com.adhishthite.tok.test.ax-pid")
    let done = expectation(description: "off-main PID lookup")
    queue.async {
      XCTAssertEqual(provider.frontmostPID(), 1234)
      done.fulfill()
    }
    wait(for: [done], timeout: 1.0)
  }
}
