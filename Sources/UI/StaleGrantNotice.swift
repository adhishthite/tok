// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import SwiftUI

/// Says that macOS shows a permission as on while it does not work, and how to repair it.
struct StaleGrantNotice: View {
  let detail: String

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      Label("A permission stopped working", systemImage: "exclamationmark.triangle")
        .font(.callout.weight(.medium))
      Text(
        "macOS shows Tok as allowed, but the permission has no effect. In System Settings, open Privacy & Security, remove Tok from Accessibility and Input Monitoring, then add it again."
      )
      .font(.callout).foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
      Text(detail).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .combine)
  }
}
