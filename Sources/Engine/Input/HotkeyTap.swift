// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics

/// One listen-only event tap. Created, switched, and invalidated on the hotkey thread only.
protocol HotkeyTap: AnyObject {
  func setEnabled(_ enabled: Bool)
  func invalidate()
}
