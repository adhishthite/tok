// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import ApplicationServices
import XCTest

@testable import TokEngine

final class PermissionHealthProbeTests: XCTestCase {
  private func checkAX(_ status: AXError) async -> PermissionHealthProbe.Result {
    await PermissionHealthProbe(
      accessibilityGranted: { true }, inputMonitoringGranted: { true },
      focusedApplicationProbe: { status }, listenOnlyProbe: { true }
    ).check()
  }

  func testNoValueVerifiesTheReturnedApplicationOrUsesWorkspaceOnlyWhenMissing() async {
    for returned in [true, false] {
      let query = AXFocusQuery(
        system: { attribute in
          XCTAssertEqual(attribute, kAXFocusedApplicationAttribute)
          return (.noValue, returned ? AXUIElementCreateApplication(41) : nil)
        },
        setTimeout: { _, timeout in
          XCTAssertGreaterThan(timeout, 0)
          XCTAssertLessThanOrEqual(timeout, FrontmostAppCache.queryTimeout)
          return .success
        },
        readFrontmost: { application in
          XCTAssertEqual(AXFocusQuery.pid(application), returned ? 41 : 42)
          return (.success, returned ? kCFBooleanTrue : kCFBooleanFalse)
        })
      let status = PermissionHealthProbe.probeFocusedApplication(query: query) {
        XCTAssertFalse(returned)
        return 42
      }
      let result = await checkAX(status)
      XCTAssertEqual(result, .healthy)
    }
  }

  func testRealAXFailuresAndBrokenFallbackRemainStale() async {
    for error: AXError in [.cannotComplete, .apiDisabled] {
      for initial: AXError in [error, .noValue] {
        let query = AXFocusQuery(
          system: { _ in (initial, AXUIElementCreateApplication(41)) },
          setTimeout: { _, _ in .success },
          readFrontmost: { _ in
            XCTAssertEqual(initial, .noValue)
            return (error, nil)
          })
        let result = await checkAX(PermissionHealthProbe.probeFocusedApplication(query: query))
        XCTAssertEqual(
          result,
          .staleGrant(detail: "Accessibility focus probe failed (status \(error.rawValue))."))
      }
    }
    let missing = AXFocusQuery(
      system: { _ in (.noValue, nil) }, setTimeout: { _, _ in .success },
      readFrontmost: { _ in (.success, nil) })
    for pid: pid_t? in [nil, 42] {
      let status = PermissionHealthProbe.probeFocusedApplication(query: missing) { pid }
      let result = await checkAX(status)
      XCTAssertEqual(
        result, .staleGrant(detail: "Accessibility focus probe failed (status -25212)."))
    }
  }

  func testChecksBothGrantsOffMain() async {
    let probe = PermissionHealthProbe(
      accessibilityGranted: {
        XCTAssertFalse(Thread.isMainThread)
        return true
      }, inputMonitoringGranted: { true },
      focusedApplicationProbe: {
        XCTAssertFalse(Thread.isMainThread)
        return .success
      },
      listenOnlyProbe: {
        XCTAssertFalse(Thread.isMainThread)
        return true
      })
    let result = await probe.check()
    XCTAssertEqual(result, .healthy)
  }

  func testDeniedDoesNotProbeAndCanSkipOptionalInputMonitoring() async {
    let probe = PermissionHealthProbe(
      accessibilityGranted: { true }, inputMonitoringGranted: { false },
      focusedApplicationProbe: { .success },
      listenOnlyProbe: {
        XCTFail("The optional or denied tap must not run")
        return false
      })
    let denied = await probe.check()
    let healthy = await probe.check(requiresInputMonitoring: false)
    XCTAssertEqual(denied, .denied)
    XCTAssertEqual(healthy, .healthy)
  }

  func testGrantedPreflightWithBrokenProbeIsStale() async {
    let axProbe = PermissionHealthProbe(
      accessibilityGranted: { true }, inputMonitoringGranted: { true },
      focusedApplicationProbe: { .cannotComplete },
      listenOnlyProbe: {
        XCTFail("A failed AX probe must short circuit")
        return false
      })
    let tapProbe = PermissionHealthProbe(
      accessibilityGranted: { true }, inputMonitoringGranted: { true },
      focusedApplicationProbe: { .success }, listenOnlyProbe: { false })
    let axResult = await axProbe.check()
    let tapResult = await tapProbe.check()
    XCTAssertEqual(
      axResult, .staleGrant(detail: "Accessibility focus probe failed (status -25204)."))
    XCTAssertEqual(
      tapResult, .staleGrant(detail: "Input Monitoring could not create a listen-only event tap."))
  }
}
