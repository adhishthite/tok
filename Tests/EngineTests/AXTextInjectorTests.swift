// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import ApplicationServices
import Foundation
import XCTest

@testable import TokEngine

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
      var fallbackReasons: [AXTextInjector.FallbackReason] = []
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
      ) { reason in
        fallbackReasons.append(reason)
      }
      XCTAssertEqual(outcome, .fallback(.excludedApp), "bundleID: \(bundleID)")
      XCTAssertEqual(fallbackReasons, [.excludedApp], "bundleID: \(bundleID)")
      XCTAssertEqual(outcome.fallbackReason?.label, "excluded_app")
      XCTAssertTrue(outcome.shouldFallbackToClipboard)
      XCTAssertTrue(provider.calls.isEmpty, "excluded app must not call AX: \(bundleID)")
      XCTAssertEqual(clockReads, 0, "excluded app must not read clock: \(bundleID)")
    }
  }

  func testSuccessInsertsSelectedTextAndSharesFiftyMillisecondBudget() {
    XCTAssertEqual(AXTextInjector.defaultTimeoutSeconds, 0.050, accuracy: 0.0001)
    for role in [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole] as [String] {
      let provider = FakeAXProvider()
      provider.roleResult = .value(role)
      var now: TimeInterval = 10.0
      var fallbackCalled = false

      provider.onFocusedElement = { now += 0.010 }
      provider.onRole = { now += 0.010 }
      provider.onSettable = { now += 0.010 }

      let injector = AXTextInjector(provider: provider, now: { now })
      let outcome = injector.inject(
        text: "Hello world ", targetPID: 4242, bundleID: "com.apple.TextEdit"
      ) { _ in
        fallbackCalled = true
      }

      XCTAssertEqual(outcome, .inserted)
      XCTAssertFalse(outcome.shouldFallbackToClipboard)
      XCTAssertFalse(fallbackCalled)
      XCTAssertEqual(provider.writtenTexts, ["Hello world "])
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
          "setMessagingTimeout",
          "isSelectedTextSettable",
          "frontmostPID",
          "setMessagingTimeout",
          "setSelectedText",
        ]
      )
      XCTAssertEqual(provider.recordedTimeouts.count, 4)
      XCTAssertEqual(provider.recordedTimeouts[0], 0.050, accuracy: 0.0001)
      XCTAssertEqual(provider.recordedTimeouts[1], 0.040, accuracy: 0.0001)
      XCTAssertEqual(provider.recordedTimeouts[2], 0.030, accuracy: 0.0001)
      XCTAssertEqual(provider.recordedTimeouts[3], 0.020, accuracy: 0.0001)
    }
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
          provider.onSetMessagingTimeout = { count in if count == 4 { expire() } }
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
      XCTAssertTrue(outcome.shouldFallbackToClipboard, "stage: \(stage)")
      XCTAssertTrue(provider.writtenTexts.isEmpty, "must not write after expiry at \(stage)")
    }
  }

  func testFocusedElementPIDMismatchAndMidCheckFocusChangeFallBackBeforeWrite() {
    let elementMismatchProvider = FakeAXProvider()
    elementMismatchProvider.elementPIDResult = .value(9999)
    let elementMismatch = AXTextInjector(provider: elementMismatchProvider).inject(
      text: "hello", targetPID: 4242, bundleID: "com.apple.Notes")
    XCTAssertEqual(elementMismatch, .fallback(.targetMismatch))
    XCTAssertTrue(elementMismatch.shouldFallbackToClipboard)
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
    XCTAssertTrue(focusChanged.shouldFallbackToClipboard)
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
      .success, .success, .success, .illegalArgument,
    ]
    let writeOutcome = AXTextInjector(provider: writeTimeoutProvider).inject(
      text: "hello", targetPID: 4242, bundleID: "com.apple.Notes")
    XCTAssertEqual(writeOutcome, .fallback(.rejected(.illegalArgument)))
    XCTAssertTrue(writeOutcome.shouldFallbackToClipboard)
    XCTAssertTrue(writeTimeoutProvider.writtenTexts.isEmpty)
  }

  func testTargetMismatchNonEditableAndNonSettableFallBackBeforeWrite() {
    let mismatchProvider = FakeAXProvider()
    mismatchProvider.pid = 9999
    let mismatch = AXTextInjector(provider: mismatchProvider).inject(
      text: "hello", targetPID: 4242, bundleID: "com.apple.Notes")
    XCTAssertEqual(mismatch, .fallback(.targetMismatch))
    XCTAssertTrue(mismatch.shouldFallbackToClipboard)
    XCTAssertEqual(mismatchProvider.calls, ["frontmostPID"])

    let roleProvider = FakeAXProvider()
    roleProvider.roleResult = .value(kAXButtonRole as String)
    let roleOutcome = AXTextInjector(provider: roleProvider).inject(
      text: "hello", targetPID: 4242, bundleID: "com.apple.Notes")
    XCTAssertEqual(roleOutcome, .fallback(.roleNotEditable))
    XCTAssertTrue(roleOutcome.shouldFallbackToClipboard)
    XCTAssertTrue(roleProvider.writtenTexts.isEmpty)

    let settableProvider = FakeAXProvider()
    settableProvider.settableResult = .value(false)
    let settableOutcome = AXTextInjector(provider: settableProvider).inject(
      text: "hello", targetPID: 4242, bundleID: "com.apple.Notes")
    XCTAssertEqual(settableOutcome, .fallback(.attributeNotSettable))
    XCTAssertTrue(settableOutcome.shouldFallbackToClipboard)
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
      var fallbackReasons: [AXTextInjector.FallbackReason] = []
      let outcome = AXTextInjector(provider: provider).inject(
        text: "hello", targetPID: 4242, bundleID: "com.apple.Notes"
      ) { reason in
        fallbackReasons.append(reason)
      }
      XCTAssertEqual(outcome, .fallback(.rejected(error)), "error: \(error.rawValue)")
      XCTAssertEqual(fallbackReasons, [.rejected(error)], "error: \(error.rawValue)")
      XCTAssertTrue(outcome.shouldFallbackToClipboard, "error: \(error.rawValue)")
    }
  }

  func testCannotCompleteAndUncertainPostWriteResultsAreIndeterminateWithoutFallback() {
    var fallbackCalled = false
    let cannotCompleteProvider = FakeAXProvider()
    cannotCompleteProvider.setSelectedTextStatus = .cannotComplete
    let cannotComplete = AXTextInjector(provider: cannotCompleteProvider).inject(
      text: "hello", targetPID: 4242, bundleID: "com.apple.Notes"
    ) { _ in fallbackCalled = true }
    XCTAssertEqual(cannotComplete, .indeterminate(.cannotComplete))
    XCTAssertFalse(cannotComplete.shouldFallbackToClipboard)
    XCTAssertFalse(fallbackCalled)

    let uncertainProvider = FakeAXProvider()
    uncertainProvider.setSelectedTextStatus = .failure
    let uncertain = AXTextInjector(provider: uncertainProvider, now: { 1.0 }).inject(
      text: "hello", targetPID: 4242, bundleID: "com.apple.Notes"
    ) { _ in fallbackCalled = true }
    XCTAssertEqual(uncertain, .indeterminate(.unexpectedError))
    XCTAssertFalse(uncertain.shouldFallbackToClipboard)
    XCTAssertFalse(fallbackCalled)

    let postWriteTimeoutProvider = FakeAXProvider()
    var now: TimeInterval = 2.0
    postWriteTimeoutProvider.onSetSelectedText = { now += 0.060 }
    postWriteTimeoutProvider.setSelectedTextStatus = .failure
    let postWriteTimeout = AXTextInjector(provider: postWriteTimeoutProvider, now: { now }).inject(
      text: "hello", targetPID: 4242, bundleID: "com.apple.Notes"
    ) { _ in fallbackCalled = true }
    XCTAssertEqual(postWriteTimeout, .indeterminate(.deadlineExceeded))
    XCTAssertFalse(postWriteTimeout.shouldFallbackToClipboard)
    XCTAssertFalse(fallbackCalled)
  }

  func testPreWriteCannotCompleteRemainsSafeFallback() {
    let provider = FakeAXProvider()
    provider.focusedResult = .error(.cannotComplete)
    let outcome = AXTextInjector(provider: provider).inject(
      text: "hello", targetPID: 4242, bundleID: "com.apple.Notes")
    XCTAssertEqual(outcome, .fallback(.noFocusedElement))
    XCTAssertTrue(outcome.shouldFallbackToClipboard)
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
    XCTAssertEqual(applied, [0.050], "an element never starts on the 0.25 s process default")
    XCTAssertEqual(provider.setMessagingTimeout(element, timeoutSeconds: 0.020), .success)
    XCTAssertEqual(provider.setMessagingTimeout(element, timeoutSeconds: 0), .success)
    XCTAssertEqual(applied, [0.050, 0.020, SystemAXProvider.minimumTimeoutSeconds])
  }

  func testSystemAXProviderUsesInjectedCurrentPIDWithoutMainSync() {
    let provider = SystemAXProvider(currentPID: { 1234 })
    let queue = DispatchQueue(label: "com.adhishthite.tok.test.ax-pid")
    var observed: pid_t?
    let done = expectation(description: "off-main PID lookup")
    queue.async {
      observed = provider.frontmostPID()
      done.fulfill()
    }
    wait(for: [done], timeout: 1.0)
    XCTAssertEqual(observed, 1234)
  }
}
