// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import XCTest

@testable import TokEngine

final class MicrophonePolicyTests: XCTestCase {
  func testPostDictationWarmHoldDefaultsClampsAndEnablesPreRoll() throws {
    let hold = try XCTUnwrap(SettingCatalog.all.first { $0.key == "MIC_WARM_HOLD_SECONDS" })
    let holdCondition = try XCTUnwrap(hold.enabledWhen)
    let preRoll = try XCTUnwrap(SettingCatalog.all.first { $0.key == "PRE_ROLL_MS" })
    let preRollCondition = try XCTUnwrap(preRoll.enabledWhen)
    XCTAssertFalse(hold.restartsEngine)
    XCTAssertEqual(EngineConfiguration.load(values: [:]).micWarmHoldSeconds, 0)
    for (warm, seconds, effective) in [
      ("false", "0", 0), ("false", "25", 25), ("true", "0", 0),
      ("1", "500", 300), ("false", "-1", 0),
    ] {
      let values = ["KEEP_MICROPHONE_WARM": warm, "MIC_WARM_HOLD_SECONDS": seconds]
      let config = EngineConfiguration.load(values: values)
      XCTAssertEqual(config.micWarmHoldSeconds, effective)
      XCTAssertEqual(holdCondition.isSatisfied { values[$0] ?? "" }, !config.keepMicrophoneWarm)
      XCTAssertEqual(
        preRollCondition.isSatisfied { values[$0] ?? "" },
        config.keepMicrophoneWarm || effective > 0)
    }
  }

  func testOnDemandSetupLeavesMicrophoneClosed() {
    let audio = AudioCaptureEngine()
    XCTAssertTrue(audio.setup(startImmediately: false))
    XCTAssertFalse(audio.isEngineRunning)
    XCTAssertFalse(EngineConfiguration().keepMicrophoneWarm)
  }

  func testWarmCaptureIsExplicitlySelectable() {
    XCTAssertTrue(
      EngineConfiguration.load(values: ["KEEP_MICROPHONE_WARM": "true"]).keepMicrophoneWarm)
  }
}
