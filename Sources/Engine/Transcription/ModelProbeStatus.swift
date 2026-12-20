// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

public enum ModelProbeStatus: Equatable, Sendable {
  case available
  case unavailable(httpStatus: Int)
  case invalidModelID
  case missingAPIKey
  case requestFailed(httpStatus: Int)

  init(httpStatus: Int) {
    switch httpStatus {
    case 200...299: self = .available
    case 403, 404: self = .unavailable(httpStatus: httpStatus)
    default: self = .requestFailed(httpStatus: httpStatus)
    }
  }
}
