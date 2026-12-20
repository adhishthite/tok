// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import SwiftUI
import TokEngine

struct MicrophonePicker: View {
  @Binding var selection: String
  @State private var microphones = MicrophoneListStore()

  var body: some View {
    MicrophonePickerContent(selection: $selection, devices: microphones.devices)
      .onAppear { microphones.start() }
      .onDisappear { microphones.stop() }
  }
}

struct MicrophonePickerContent: View {
  @Binding var selection: String
  let devices: [InputDeviceCatalog.Device]

  var body: some View {
    Picker("Microphone", selection: $selection) {
      ForEach(MicrophoneChoice.options(devices: devices, selection: selection)) { choice in
        Text(choice.label).tag(choice.id)
      }
    }
  }
}

struct SettingRow: View {
  let setting: SettingDefinition
  @Environment(DictationStore.self) private var store
  /// Drafts commit on Return or focus loss so typing never restarts the engine per keystroke.
  @State private var textDraft = ""
  @State private var intDraft = 0
  @State private var doubleDraft = 0.0
  @FocusState private var editing: Bool

  init(setting: SettingDefinition) { self.setting = setting }
  init?(key: String) {
    guard let setting = SettingCatalog[key] else { return nil }
    self.setting = setting
  }

  private var overridden: Bool { store.settings.isOverridden(setting.key) }
  private var enabled: Bool { setting.enabledWhen?.isSatisfied(store.settings.string) ?? true }
  private var storedValue: String { store.settings.string(setting.key) }

  var body: some View {
    VStack(alignment: .leading, spacing: 5) {
      control
        .accessibilityHint(setting.help)
        .disabled(overridden || !enabled)
      Text(caption).secondary().fixedSize(horizontal: false, vertical: true)
      if overridden { Label("Set by environment", systemImage: "terminal").secondary() }
    }.padding(.vertical, 4)
      .onAppear { seedDraft() }
      .onChange(of: storedValue) { seedDraft() }
      .onSubmit { commitDraft() }
      .onChange(of: editing) { if !editing { commitDraft() } }
      .onDisappear { if editing { commitDraft() } }
  }

  @ViewBuilder private var control: some View {
    switch setting.kind {
    case .toggle:
      Toggle(setting.title, isOn: store.settings.toggle(setting.key))
    case .choice(let options):
      Picker(setting.title, selection: store.settings.text(setting.key)) {
        ForEach(options, id: \.self) { option in Text(label(option)).tag(option) }
      }
    case .integer:
      numericField {
        TextField(setting.title, value: $intDraft, format: .number.grouping(.never))
          .focused($editing)
      }
    case .decimal:
      numericField {
        TextField(
          setting.title, value: $doubleDraft,
          format: .number.grouping(.never).precision(
            .fractionLength(setting.unit?.fractionDigits ?? 0...2))
        ).focused($editing)
      }
    case .text:
      LabeledContent(setting.title) {
        HStack {
          TextField(setting.title, text: $textDraft, prompt: Text(setting.prompt ?? setting.title))
            .labelsHidden().textFieldStyle(.roundedBorder).frame(width: 280)
            .focused($editing)
          if let slot = ModelCatalog.slot(forSetting: setting.key) {
            Menu {
              ForEach(ModelCatalog.models(for: slot), id: \.self) { model in
                Button(model) {
                  textDraft = model
                  store.settings.set(setting.key, model, syncCatalogPrices: true)
                }
              }
            } label: {
              Label("Catalog models", systemImage: "list.bullet")
            }
            .labelStyle(.iconOnly).menuStyle(.borderlessButton).fixedSize()
            .help(
              "Choose a model. Prices that match the previous model's catalog rates update automatically."
            )
          }
        }
      }
    case .microphone:
      MicrophonePicker(selection: store.settings.text(setting.key))
    }
  }

  private func numericField(@ViewBuilder field: () -> some View) -> some View {
    LabeledContent(setting.title) {
      HStack(spacing: 6) {
        field().labelsHidden().multilineTextAlignment(.trailing)
          .textFieldStyle(.roundedBorder).frame(width: 96)
        if let unit = setting.unit {
          Text(unit.label).foregroundStyle(.secondary).frame(minWidth: 30, alignment: .leading)
        }
      }
    }
  }

  private var caption: String {
    let bounds: ClosedRange<Double>
    switch setting.kind {
    case .integer(let range): bounds = Double(range.lowerBound)...Double(range.upperBound)
    case .decimal(let range): bounds = range
    default: return setting.help
    }
    let format = FloatingPointFormatStyle<Double>.number.grouping(.never)
      .precision(.fractionLength(0...2))
    let unit = setting.unit.map { " \($0.label)" } ?? ""
    return
      "\(setting.help) Range \(bounds.lowerBound.formatted(format)) to \(bounds.upperBound.formatted(format))\(unit)."
  }

  private func seedDraft() {
    switch setting.kind {
    case .text: textDraft = storedValue
    case .integer(let range): intDraft = Int(storedValue) ?? range.lowerBound
    case .decimal(let range): doubleDraft = Double(storedValue) ?? range.lowerBound
    default: break
    }
  }

  private func commitDraft() {
    let value: String? =
      switch setting.kind {
      case .text: textDraft
      case .integer(let range): edited(intDraft, in: range)
      case .decimal(let range): edited(doubleDraft, in: range)
      default: nil
      }
    if let value, value != storedValue { store.settings.set(setting.key, value) }
    seedDraft()
  }

  /// Compares numerically so leaving a field untouched never rewrites "3.50" as "3.5".
  private func edited<Value: Comparable & LosslessStringConvertible>(
    _ draft: Value, in range: ClosedRange<Value>
  ) -> String? {
    let clamped = min(range.upperBound, max(range.lowerBound, draft))
    return clamped == Value(storedValue) ? nil : String(clamped)
  }

  private func label(_ value: String) -> String {
    switch value {
    case "fn": "Fn / Globe"
    case "push_to_talk": "Hold to speak"
    case "toggle": "Press to start and stop"
    default: value.replacingOccurrences(of: "_", with: " ").capitalized
    }
  }
}
