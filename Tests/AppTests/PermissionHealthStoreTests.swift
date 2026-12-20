// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import XCTest
import os

@testable import Tok
@testable import TokEngine

@MainActor
final class PermissionHealthStoreTests: XCTestCase {
  private static let stale = PermissionHealthProbe.Result.staleGrant(detail: "Fixture detail.")

  /// Answers in order, then repeats the last answer.
  private func makeHealth(
    _ answers: [PermissionHealthProbe.Result], probes: OSAllocatedUnfairLock<Int>
  ) -> PermissionHealthStore {
    PermissionHealthStore(confirmationDelay: .zero, minimumInterval: 0) {
      XCTAssertFalse(answers.isEmpty)
      let index = probes.withLock { count in
        defer { count += 1 }
        return count
      }
      return answers[min(index, answers.count - 1)]
    }
  }

  func testAStaleGrantReachesTheDictationStoreAndClears() async {
    let probes = OSAllocatedUnfairLock(initialState: 0)
    let health = makeHealth(
      [Self.stale, Self.stale, Self.stale, Self.stale, .healthy], probes: probes)
    let suite = "TokPermissionHealthTests.\(UUID().uuidString)"
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
      UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
      try? FileManager.default.removeItem(at: directory)
    }
    let store = DictationStore(
      settings: SettingsStore(
        defaults: UserDefaults(suiteName: suite)!, supportDirectory: directory,
        readKey: { nil }, invalidateKeyCache: {}),
      permissionHealth: health,
      currentPermissions: {
        PermissionStatus(microphone: true, accessibility: true, inputMonitoring: true)
      })
    // Paused, so a refresh with every permission granted cannot start a real engine.
    store.setPaused(true)
    store.refreshPermissions()
    XCTAssertNil(store.staleGrantDetail, "the refresh returns before the probe answers")
    await health.check?.value
    XCTAssertEqual(store.staleGrantDetail, "Fixture detail.")
    store.refreshPermissions()
    await health.check?.value
    let warnings = store.diagnostics.filter { $0.category == "PERMISSION" }
    XCTAssertEqual(warnings.count, 1, "a grant that stays stale is logged once")
    XCTAssertEqual(warnings.first?.level, .warning)
    store.refreshPermissions()
    await health.check?.value
    XCTAssertNil(store.staleGrantDetail)
    XCTAssertEqual(health.result, .healthy)
  }

  func testOneFailedProbeIsNotAStaleGrant() async {
    let probes = OSAllocatedUnfairLock(initialState: 0)
    let health = makeHealth([Self.stale, .healthy], probes: probes)
    health.refresh(granted: true)
    await health.check?.value
    XCTAssertEqual(health.result, .healthy)
    XCTAssertEqual(probes.withLock { $0 }, 2)
  }

  func testAMissingPermissionIsDeniedWithoutAProbe() async {
    let probes = OSAllocatedUnfairLock(initialState: 0)
    let health = makeHealth([Self.stale], probes: probes)
    health.refresh(granted: true)
    let running = health.check
    health.refresh(granted: false)
    XCTAssertEqual(health.result, .denied)
    await running?.value
    XCTAssertEqual(health.result, .denied, "a late answer cannot overrule a revoked permission")
    XCTAssertNil(health.staleGrantDetail)
  }

  func testChecksAreSpacedOut() async {
    let probes = OSAllocatedUnfairLock(initialState: 0)
    let health = PermissionHealthStore(confirmationDelay: .zero, minimumInterval: 600) {
      probes.withLock { $0 += 1 }
      return .healthy
    }
    for _ in 0..<3 {
      health.refresh(granted: true)
      await health.check?.value
    }
    XCTAssertEqual(probes.withLock { $0 }, 1)
  }
}
