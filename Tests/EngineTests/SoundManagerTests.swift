// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import XCTest
import os

@testable import TokEngine

final class SoundManagerTests: XCTestCase {
  func testLoadsOnlyTheRequestedSoundOffMain() {
    let loaded = expectation(description: "loader called")
    let names = OSAllocatedUnfairLock(initialState: [String]())
    let queue = DispatchQueue(label: "sounds-test")
    let sounds = SoundManager(queue: queue) { name in
      XCTAssertFalse(Thread.isMainThread)
      names.withLock { $0.append(name) }
      loaded.fulfill()
      return nil
    }
    queue.sync { XCTAssertEqual(names.withLock { $0 }, []) }
    sounds.play("ready", volume: 0.35)
    wait(for: [loaded], timeout: 2)
    XCTAssertEqual(names.withLock { $0 }, ["ready"])
  }
}
