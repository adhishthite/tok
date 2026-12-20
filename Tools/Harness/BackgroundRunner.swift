// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

/// A benchmark that needs no speakers or microphone and runs to completion off the main thread.
protocol BackgroundRunner: AnyObject {
  /// Finishes the work in flight and takes no more.
  func requestStop()
  /// Returns the process exit status.
  func run() -> Int32
}
