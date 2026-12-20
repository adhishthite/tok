// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Security
import XCTest
import os

@testable import Tok

final class KeychainReadCacheTests: XCTestCase {
  func testUnavailableExpiresAfterThirtySecondsAndSignedOutIsNotCached() {
    let time = OSAllocatedUnfairLock(initialState: 100.0)
    let reads = OSAllocatedUnfairLock(initialState: 0)
    let cache = KeychainReadCache(
      now: { time.withLock { $0 } },
      read: {
        let count = reads.withLock {
          $0 += 1
          return $0
        }
        return count == 1 ? .unavailable(status: errSecNotAvailable) : .signedOut
      })
    XCTAssertEqual(cache.state(), .unavailable(status: errSecNotAvailable))
    time.withLock { $0 = 129.999 }
    XCTAssertEqual(cache.state(), .unavailable(status: errSecNotAvailable))
    XCTAssertEqual(reads.withLock { $0 }, 1)

    time.withLock { $0 = 130.0 }
    XCTAssertEqual(cache.state(), .signedOut)
    XCTAssertEqual(cache.state(), .signedOut)
    XCTAssertEqual(reads.withLock { $0 }, 3)
  }

  func testBypassAndInvalidationRetryImmediately() {
    let reads = OSAllocatedUnfairLock(initialState: 0)
    let cache = KeychainReadCache(
      now: { 100 },
      read: {
        let count = reads.withLock {
          $0 += 1
          return $0
        }
        return count < 3 ? .unavailable(status: errSecInteractionNotAllowed) : .signedOut
      })
    XCTAssertEqual(cache.state(), .unavailable(status: errSecInteractionNotAllowed))
    XCTAssertEqual(
      cache.state(bypassCache: true), .unavailable(status: errSecInteractionNotAllowed))
    XCTAssertEqual(reads.withLock { $0 }, 2)
    cache.invalidateCache()
    XCTAssertEqual(cache.state(), .signedOut)
    XCTAssertEqual(reads.withLock { $0 }, 3)
  }
}
