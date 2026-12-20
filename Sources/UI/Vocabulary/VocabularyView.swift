// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import SwiftUI

private struct VocabularySuggestionsView: View {
  @Bindable var model: VocabularyEditorModel
  let addSelected: () -> Void
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Text("Review suggestions").font(.title2.weight(.semibold))
      Text("Choose terms and replacements that match what you mean.").foregroundStyle(.secondary)
      List(model.suggestions) { suggestion in
        Toggle(
          isOn: Binding(
            get: { model.selected.contains(suggestion.id) },
            set: {
              model.selected =
                $0
                ? model.selected.union([suggestion.id])
                : model.selected.subtracting([suggestion.id])
            })
        ) {
          VStack(alignment: .leading, spacing: 4) {
            Text(suggestion.line).font(.system(.body, design: .monospaced))
            Text(suggestion.reason).secondary()
          }.padding(.vertical, 4)
        }.toggleStyle(.checkbox)
      }
      HStack {
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        Spacer()
        Button("Add selected", action: addSelected).buttonStyle(.borderedProminent)
          .disabled(model.selected.isEmpty).keyboardShortcut(.defaultAction)
      }
    }.padding(24).frame(width: 540, height: 450)
  }
}

struct VocabularyView: View {
  @Bindable var model: VocabularyEditorModel
  let save: () -> Void
  let analyze: () -> Void
  let cancelAnalysis: () -> Void
  let addSelected: () -> Void
  @State private var confirmAnalysis = false

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      VStack(alignment: .leading, spacing: 6) {
        Text("Words that sound like you").font(.title2.weight(.semibold))
        Text("Add one term per line. Use wrong => right for a replacement.")
          .foregroundStyle(.secondary)
      }.padding(22)
      Divider()
      TextEditor(text: $model.contents)
        .font(.system(.body, design: .monospaced))
        .autocorrectionDisabled().padding(12)
        .accessibilityLabel("Vocabulary terms and replacement rules")
      Divider()
      HStack {
        if model.analyzing {
          ProgressView().controlSize(.small)
          Text("Finding suggestions…").font(.callout)
          Button("Cancel", action: cancelAnalysis)
        } else {
          Button("Analyze history…", systemImage: "sparkles") { confirmAnalysis = true }
            .help("Find vocabulary terms and replacements from saved dictations.")
        }
        Spacer()
        Button("Save", action: save).keyboardShortcut("s")
      }.padding(16)
      if let message = model.message {
        Text(message).secondary(.callout).padding([.horizontal, .bottom], 16)
      }
    }
    .frame(minWidth: 620, minHeight: 420)
    .confirmationDialog("Find vocabulary suggestions?", isPresented: $confirmAnalysis) {
      Button("Analyze history", action: analyze)
    } message: {
      Text(
        "This sends up to 500 saved dictations from the last 30 days, the app you dictated each one into, your vocabulary, and observed word corrections to Gemini. No timestamps are sent. You choose which suggestions to add."
      )
    }
    .sheet(
      isPresented: Binding(
        get: { !model.suggestions.isEmpty },
        set: { if !$0 { (model.suggestions, model.selected) = ([], []) } })
    ) {
      VocabularySuggestionsView(model: model, addSelected: addSelected)
    }
  }
}
