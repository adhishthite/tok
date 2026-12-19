// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

/// How much of a running engine a changed setting has to rebuild. Scopes are ordered, so a
/// burst of edits is applied once at the widest scope any of them needs (`max`).
public enum SettingReloadScope: Int, Comparable, Sendable {
  /// Read per use. Applies at once and never interrupts anything.
  case hot = 0
  /// Read by the live session or the streaming frames. The live client is replaced between
  /// turns; the microphone, the shortcut and the overlay keep running.
  case reconnectLive = 1
  /// Read when the engine is built. The engine is stopped and started again.
  case restartEngine = 2

  public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}
