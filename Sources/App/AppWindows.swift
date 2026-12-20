// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AppKit
import SwiftUI
import TokEngine

extension NSWindow {
  /// A resizable window around a SwiftUI view, restored to its last frame.
  convenience init(
    _ title: String, autosave: String, size: NSSize, minimum: NSSize, content: some View
  ) {
    self.init(contentViewController: NSHostingController(rootView: content))
    self.title = title
    styleMask = [.titled, .closable, .miniaturizable, .resizable]
    contentMinSize = minimum
    setContentSize(size)
    center()
    setFrameAutosaveName(autosave)
  }

  func bringToFront() {
    makeKeyAndOrderFront(nil)
    NSApplication.shared.activate(ignoringOtherApps: true)
  }
}

@MainActor
final class SetupWindow: NSObject, NSWindowDelegate {
  private weak var store: DictationStore?
  private var controller: NSWindowController?

  func show(store: DictationStore) {
    self.store = store
    if controller == nil {
      let content = SetupStatusView(onDone: { [weak self] in self?.controller?.close() })
      let window = NSWindow(
        "Set up Tok", autosave: "TokSetup", size: NSSize(width: 580, height: 700),
        minimum: NSSize(width: 540, height: 620), content: content.environment(store))
      window.delegate = self
      controller = NSWindowController(window: window)
    }
    controller?.showWindow(nil)
    controller?.window?.bringToFront()
    store.reportRuntime()
  }

  func windowWillClose(_ notification: Notification) {
    store?.setShortcutTesting(false)
    controller = nil
  }
}

@MainActor
final class VocabularyDocument: NSDocument {
  let model = VocabularyEditorModel()
  weak var settings: SettingsStore?
  var didClose: (() -> Void)?
  private var reading = false
  private var analysis: Task<Void, Never>?

  override init() {
    super.init()
    model.didEdit = { [weak self] in
      if let self, !self.reading { self.updateChangeCount(.changeDone) }
    }
  }

  override nonisolated class var autosavesInPlace: Bool { false }
  override class var readableTypes: [String] { ["public.plain-text"] }
  override class var writableTypes: [String] { readableTypes }
  override class func isNativeType(_ type: String) -> Bool { readableTypes.contains(type) }
  override func data(ofType typeName: String) throws -> Data { Data(model.contents.utf8) }

  override func read(from data: Data, ofType typeName: String) throws {
    guard let text = String(data: data, encoding: .utf8) else {
      throw CocoaError(.fileReadInapplicableStringEncoding)
    }
    let install: @MainActor @Sendable () -> Void = {
      self.reading = true
      self.model.contents = text
      self.reading = false
    }
    if Thread.isMainThread {
      MainActor.assumeIsolated { install() }
    } else {
      DispatchQueue.main.sync { install() }
    }
  }

  override func makeWindowControllers() {
    let content = VocabularyView(
      model: model, save: { [weak self] in self?.save(nil) },
      analyze: { [weak self] in self?.requestSuggestions() },
      cancelAnalysis: { [weak self] in self?.analysis?.cancel() },
      addSelected: { [weak self] in self?.addSelected() })
    addWindowController(
      NSWindowController(
        window: NSWindow(
          "Vocabulary", autosave: "TokVocabulary", size: NSSize(width: 780, height: 560),
          minimum: NSSize(width: 620, height: 420), content: content)))
  }

  private func requestSuggestions() {
    guard !model.analyzing, let settings else { return }
    (model.analyzing, model.message) = (true, nil)
    let config = settings.configuration
    analysis = Task { [weak model] in
      defer { model?.analyzing = false }
      do {
        let suggestions = try await VocabularyAnalyzer.analyze(configuration: config)
        guard !Task.isCancelled, let model else { return }
        (model.suggestions, model.selected) = (suggestions, [])
        if suggestions.isEmpty { model.message = "No new suggestions this time." }
      } catch is CancellationError {} catch { model?.message = error.localizedDescription }
    }
  }

  private func addSelected() {
    let lines = model.suggestions.filter { model.selected.contains($0.id) }.map(\.line)
    guard !lines.isEmpty else { return }
    replaceContents(VocabularyImport.appending(lines, to: model.contents))
    (model.suggestions, model.selected) = ([], [])
    model.message = "Suggestions added. Save to use them in dictation."
  }

  func addImportedVocabulary(_ text: String) {
    replaceContents(
      VocabularyImport.merging(text, into: model.contents), actionName: "Import vocabulary")
    model.message = "Vocabulary added. Save to use the changes in dictation."
  }

  private func replaceContents(_ text: String, actionName: String = "Add vocabulary suggestions") {
    guard text != model.contents else { return }
    let prior = model.contents
    undoManager?.registerUndo(withTarget: self) {
      $0.replaceContents(prior, actionName: actionName)
    }
    undoManager?.setActionName(actionName)
    model.contents = text
  }

  func present() {
    showWindows()
    windowControllers.first?.window?.bringToFront()
  }

  override func close() {
    analysis?.cancel()
    super.close()
    didClose?()
  }
}

@MainActor
final class VocabularyWindows {
  private var documents: [URL: VocabularyDocument] = [:]

  func connect(to settings: SettingsStore) {
    settings.stageVocabularyImport = { [weak self] url, contents in
      guard let document = self?.documents[url.canonicalFile] else { return false }
      document.addImportedVocabulary(contents)
      document.showWindows()
      return true
    }
  }

  func register(_ document: VocabularyDocument, at url: URL) {
    let url = url.canonicalFile
    document.didClose = { [weak self] in self?.documents.removeValue(forKey: url) }
    documents[url] = document
    NSDocumentController.shared.addDocument(document)
  }

  func show(settings: SettingsStore) {
    let url = settings.resolvedVocabularyURL.canonicalFile
    if let document = documents[url] { return document.present() }
    do {
      let files = SerialFileStore(
        directory: url.deletingLastPathComponent(),
        queue: DispatchQueue(label: "com.adhishthite.tok.vocabulary.files", qos: .utility))
      try files.prepareDirectory()
      if !FileManager.default.fileExists(atPath: url.path) {
        guard files.createOwnerFile(at: url, contents: Data()) else {
          throw CocoaError(.fileWriteUnknown)
        }
      }
      let document = try VocabularyDocument(contentsOf: url, ofType: "public.plain-text")
      document.settings = settings
      register(document, at: url)
      document.makeWindowControllers()
      document.present()
    } catch { NSAlert(error: error).runModal() }
  }
}
