// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

/// A dependency on other settings' effective values. A row whose condition
/// does not hold is shown disabled.
public struct SettingCondition: Sendable {
  private let evaluate: @Sendable ((String) -> String) -> Bool

  private init(_ evaluate: @escaping @Sendable ((String) -> String) -> Bool) {
    self.evaluate = evaluate
  }

  public func isSatisfied(_ value: (String) -> String) -> Bool {
    evaluate(value)
  }

  public func and(_ other: SettingCondition) -> SettingCondition {
    SettingCondition { evaluate($0) && other.evaluate($0) }
  }

  public func or(_ other: SettingCondition) -> SettingCondition {
    SettingCondition { evaluate($0) || other.evaluate($0) }
  }

  public static func isOn(_ key: String) -> SettingCondition {
    SettingCondition { ["true", "1"].contains($0(key).lowercased()) }
  }

  public static func isOff(_ key: String) -> SettingCondition {
    let on = isOn(key)
    return SettingCondition { !on.evaluate($0) }
  }

  public static func isPositive(_ key: String) -> SettingCondition {
    SettingCondition { (Double($0(key)) ?? 0) > 0 }
  }

  public static func equals(_ key: String, _ value: String) -> SettingCondition {
    SettingCondition { $0(key).lowercased() == value.lowercased() }
  }
}
