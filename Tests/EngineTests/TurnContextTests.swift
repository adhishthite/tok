// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import XCTest

@testable import TokEngine

final class TurnContextTests: XCTestCase {
  func testEachStageAddsToACopyAndLeavesTheEarlierValueAlone() {
    var configuration = EngineConfiguration()
    configuration.geminiLiveModel = "fixture-live"
    configuration.liveInputPricePer1M = 7
    let target = FrontmostApp(processIdentifier: 41, name: "Editor", bundleIdentifier: "fixture")
    let pressed = TurnContext(
      turnID: 3, target: target, configuration: configuration,
      settings: HotSettings(configuration), liveClient: nil, keyDownUptime: 100,
      keyDownEpoch: 1_000, micStateAtKeydown: "cold", msSincePrevCapture: 50)
    let capturing = pressed.showingStartingNotice().capturing(
      at: 100.25, input: nil, prerollMsUsed: 12)
    let finished = capturing.finishing(
      "release", releaseUptime: 102, keyUpEpoch: 1_002, eventQueueMs: 4)

    XCTAssertNil(pressed.captureStartMs)
    XCTAssertFalse(pressed.startingNoticeShown)
    XCTAssertNil(capturing.finishMode)
    XCTAssertEqual(finished.captureStartMs ?? 0, 250, accuracy: 1e-9)
    XCTAssertEqual(finished.prerollMsUsed, 12)
    XCTAssertTrue(finished.startingNoticeShown)
    XCTAssertEqual(finished.finishMode, "release")
    XCTAssertEqual(finished.releaseUptime, 102)
    XCTAssertEqual(finished.keyUpEpoch, 1_002)
    XCTAssertEqual(finished.eventQueueMs, 4)
    XCTAssertEqual(finished.socketStateAtKeydown, "closed", "no live client")
    XCTAssertEqual(finished.target, target)
    XCTAssertEqual(finished.turnID, 3)
    XCTAssertEqual(finished.turnToken, pressed.turnToken, "one turn, one identity")
    XCTAssertEqual(finished.settings.liveInputPricePer1M, 7)
    XCTAssertEqual(finished.configuration.geminiLiveModel, "fixture-live")
  }

  func testACancelledCaptureHasNoKeyUp() {
    let configuration = EngineConfiguration()
    let turn = TurnContext(
      turnID: 1, target: nil, configuration: configuration, settings: HotSettings(configuration),
      liveClient: nil, keyDownUptime: 1, keyDownEpoch: 1
    ).finishing("cancel")
    XCTAssertNil(turn.keyUpEpoch)
  }
}
