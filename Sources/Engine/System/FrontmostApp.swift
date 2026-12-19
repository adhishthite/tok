// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AppKit

/// The identity of an application, copied out of NSRunningApplication so any queue can hold it.
struct FrontmostApp: Equatable, Sendable {
  let processIdentifier: pid_t
  let name: String?
  let bundleIdentifier: String?

  init(processIdentifier: pid_t, name: String?, bundleIdentifier: String?) {
    self.processIdentifier = processIdentifier
    self.name = name
    self.bundleIdentifier = bundleIdentifier
  }

  init(_ application: NSRunningApplication) {
    self.init(
      processIdentifier: application.processIdentifier, name: application.localizedName,
      bundleIdentifier: application.bundleIdentifier)
  }
}
