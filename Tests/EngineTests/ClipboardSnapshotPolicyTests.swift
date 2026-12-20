// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation
import XCTest

@testable import TokEngine

final class ClipboardSnapshotPolicyTests: XCTestCase {
  func testEmptyClipboardReturnsRestorableEmptyOutcome() {
    var reads = 0
    let emptyItems = ClipboardSnapshotPolicy.capture(itemTypes: []) { _, _ in
      reads += 1
      return Data()
    }
    XCTAssertEqual(emptyItems, .empty)
    XCTAssertTrue(emptyItems.isRestorable)
    XCTAssertEqual(reads, 0)

    let emptyTypes = ClipboardSnapshotPolicy.capture(itemTypes: [[], []]) { _, _ in
      reads += 1
      return Data()
    }
    XCTAssertEqual(emptyTypes, .empty)
    XCTAssertTrue(emptyTypes.isRestorable)
    XCTAssertEqual(reads, 0)
  }

  func testCapturesMultipleItemsAndFlavorsCompletely() {
    let textData = Data("hello".utf8)
    let htmlData = Data("<b>hello</b>".utf8)
    let fileURLData = Data("file:///tmp/example.txt".utf8)

    let outcome = ClipboardSnapshotPolicy.capture(
      itemTypes: [
        ["public.utf8-plain-text", "public.html"],
        ["public.file-url", "NSFilenamesPboardType"],
      ]
    ) { index, type in
      switch (index, type) {
      case (0, "public.utf8-plain-text"): return textData
      case (0, "public.html"): return htmlData
      case (1, "public.file-url"): return fileURLData
      case (1, "NSFilenamesPboardType"): return Data("paths".utf8)
      default: return nil
      }
    }

    XCTAssertEqual(
      outcome,
      .captured([
        [
          .init(type: "public.utf8-plain-text", data: textData),
          .init(type: "public.html", data: htmlData),
        ],
        [
          .init(type: "public.file-url", data: fileURLData),
          .init(type: "NSFilenamesPboardType", data: Data("paths".utf8)),
        ],
      ])
    )
    XCTAssertTrue(outcome.isRestorable)
  }

  func testPromisedFileFlavorsSkipBeforeAnyDataRead() {
    let promisedFlavors = [
      "com.apple.pasteboard.promised-file-content-type",
      "com.apple.pasteboard.promised-file-url",
      "com.apple.pasteboard.promised-suggested-file-name",
      "NSFilesPromisePboardType",
      "nsfilespromisepboardtype",
      "com.apple.NSFilePromiseItemMetaData",
      "public.file-url-promise",
      "com.apple.file-promise",
      "org.example.promised-file-marker",
      "public.file-promise",
    ]

    for flavor in promisedFlavors {
      var reads = 0
      let outcome = ClipboardSnapshotPolicy.capture(
        itemTypes: [["public.utf8-plain-text"], [flavor]]
      ) { _, _ in
        reads += 1
        return Data("should-not-read".utf8)
      }
      XCTAssertEqual(outcome, .skipped(reason: .promisedFileFlavor), "flavor: \(flavor)")
      XCTAssertFalse(outcome.isRestorable, "flavor: \(flavor)")
      XCTAssertEqual(reads, 0, "promised flavor must skip before reading any item: \(flavor)")
    }
  }

  func testRetainedByteCapIsInclusiveAndSkipsIncompleteSnapshot() {
    let maxBytes = ClipboardSnapshotPolicy.defaultMaxSnapshotBytes
    XCTAssertEqual(maxBytes, 5 * 1024 * 1024)

    let firstChunk = Data(repeating: 0x41, count: 3 * 1024 * 1024)
    let secondChunkExact = Data(repeating: 0x42, count: 2 * 1024 * 1024)

    let exactOutcome = ClipboardSnapshotPolicy.capture(
      itemTypes: [["public.data"], ["public.rtf"]]
    ) { index, _ in
      index == 0 ? firstChunk : secondChunkExact
    }
    XCTAssertEqual(
      exactOutcome,
      .captured([
        [.init(type: "public.data", data: firstChunk)],
        [.init(type: "public.rtf", data: secondChunkExact)],
      ])
    )

    var readsWhenExceeded = 0
    let overCapOutcome = ClipboardSnapshotPolicy.capture(
      itemTypes: [["public.data"], ["public.rtf"], ["public.utf8-plain-text"]]
    ) { index, _ in
      readsWhenExceeded += 1
      switch index {
      case 0: return firstChunk
      case 1: return Data(repeating: 0x43, count: 2 * 1024 * 1024 + 1)
      default: return Data("must-not-read".utf8)
      }
    }
    XCTAssertEqual(overCapOutcome, .skipped(reason: .sizeLimitExceeded))
    XCTAssertFalse(overCapOutcome.isRestorable)
    XCTAssertEqual(readsWhenExceeded, 2, "must stop reading after cap is exceeded")
  }

  func testUnreadableRepresentationSkipsEntireSnapshot() {
    var reads = 0
    let outcome = ClipboardSnapshotPolicy.capture(
      itemTypes: [["public.utf8-plain-text", "public.html", "public.rtf"]]
    ) { _, type in
      reads += 1
      return type == "public.html" ? nil : Data("value".utf8)
    }
    XCTAssertEqual(outcome, .skipped(reason: .unreadableRepresentation))
    XCTAssertFalse(outcome.isRestorable)
    XCTAssertEqual(reads, 2)
  }

  func testClipboardPreparationUsesUserInitiatedQoSAndCachesSkippedOutcome() {
    var version = 1
    var reads = 0
    let prep = ClipboardPreparation<
      ClipboardSnapshotPolicy.Outcome<[[ClipboardSnapshotPolicy.Representation]]>
    >(
      version: { version },
      read: {
        reads += 1
        return .skipped(reason: .promisedFileFlavor)
      },
      isRestorable: { $0.isRestorable }
    )
    XCTAssertEqual(prep.queue.qos.qosClass, .userInitiated)

    let firstDone = expectation(description: "first awaitPrepared")
    var firstReady: ClipboardReadiness?
    prep.awaitPrepared(timeout: 1.0) { ready in
      firstReady = ready
      firstDone.fulfill()
    }
    wait(for: [firstDone], timeout: 2.0)
    XCTAssertEqual(firstReady, .unavailable)
    XCTAssertEqual(reads, 1)

    // A cached skip must never authorize a destructive paste.
    prep.invalidateIfStale()
    prep.prepare()
    XCTAssertFalse(prep.hasReadySnapshot())
    let secondDone = expectation(description: "second awaitPrepared")
    var secondReady: ClipboardReadiness?
    prep.awaitPrepared(timeout: 1.0) { ready in
      secondReady = ready
      secondDone.fulfill()
    }
    wait(for: [secondDone], timeout: 2.0)
    XCTAssertEqual(secondReady, .unavailable)
    XCTAssertEqual(reads, 1)
    XCTAssertNil(prep.take())

    // Advancing the version invalidates the cached skip.
    version = 2
    let thirdDone = expectation(description: "third awaitPrepared")
    prep.awaitPrepared(timeout: 1.0) { _ in thirdDone.fulfill() }
    wait(for: [thirdDone], timeout: 2.0)
    XCTAssertEqual(reads, 2)
  }
}
