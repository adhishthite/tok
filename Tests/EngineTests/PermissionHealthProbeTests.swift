// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import ApplicationServices
import XCTest

@testable import TokEngine

final class PermissionHealthProbeTests: XCTestCase {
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
