// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

/// The parts of a running engine that a live settings change replaces together. Held under
/// `DictationEngine.liveClientLock` and copied out whole, so a reader never pairs one
/// configuration with another configuration's client.
struct LiveRoute {
  let configuration: EngineConfiguration
  let client: GeminiLiveClient?
  let history: HistoryStore?
}
