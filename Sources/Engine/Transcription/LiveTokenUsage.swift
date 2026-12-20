// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

/// Token counts the Live API reported for one turn. A count the server did not send is nil,
/// never an estimate.
struct LiveTokenUsage: Equatable, Sendable {
  let inputTokens: Int?
  let outputTokens: Int?
  let totalTokens: Int?
}
