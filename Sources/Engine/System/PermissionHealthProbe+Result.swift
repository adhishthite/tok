// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

extension PermissionHealthProbe {
  public enum Result: Equatable, Sendable {
    case healthy
    case denied
    case staleGrant(detail: String)
  }
}
