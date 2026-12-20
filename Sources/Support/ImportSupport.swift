// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AppKit

enum CSVField {
  static func encode(_ text: String) -> String {
    let safe = text.first.map { "=+-@\t\r".contains($0) } == true ? "'" + text : text
    return "\"" + safe.replacingOccurrences(of: "\"", with: "\"\"") + "\""
  }
}

enum ImportTextFile {
  static let maximumBytes = 1_048_576

  static func read(_ url: URL) throws -> String {
    let properties = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
    guard properties.isRegularFile == true, let size = properties.fileSize, size <= maximumBytes
    else { throw CocoaError(.fileReadTooLarge) }
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    // Bounded again, because the file can grow after its size was read.
    let data = try handle.read(upToCount: maximumBytes + 1) ?? Data()
    guard data.count <= maximumBytes else { throw CocoaError(.fileReadTooLarge) }
    guard let text = String(data: data, encoding: .utf8) else {
      throw CocoaError(.fileReadInapplicableStringEncoding)
    }
    return text
  }
}

enum EnvImporter {
  static func read(_ url: URL) throws -> [String: String] { parse(try ImportTextFile.read(url)) }

  static func parse(_ content: String) -> [String: String] {
    var values: [String: String] = [:]
    for line in content.components(separatedBy: .newlines).map(\.trimmed) {
      guard !line.hasPrefix("#"), let separator = line.firstIndex(of: "=") else { continue }
      var value = String(line[line.index(after: separator)...]).trimmed
      if value.count >= 2, let quote = value.first, quote == value.last, "\"'".contains(quote) {
        value = String(value.dropFirst().dropLast())
      }
      values[String(line[..<separator]).trimmed] = value
    }
    return values
  }
}

extension String {
  fileprivate var trimmed: String { trimmingCharacters(in: .whitespaces) }
}

enum VocabularyImport {
  /// The vocabulary file an imported configuration names, when it is inside that folder.
  static func containedURL(path: String, configuration: URL) -> URL? {
    let folder = configuration.deletingLastPathComponent().canonicalFile
    let expanded = NSString(string: path).expandingTildeInPath
    let candidate =
      (expanded.hasPrefix("/")
      ? URL(fileURLWithPath: expanded) : folder.appendingPathComponent(expanded)).canonicalFile
    let (root, parts) = (folder.pathComponents, candidate.pathComponents)
    return parts.count > root.count && parts.starts(with: root) ? candidate : nil
  }

  static func merging(_ imported: String, into existing: String) -> String {
    var seen = Set(existing.components(separatedBy: .newlines).map(\.trimmed))
    let additions = imported.components(separatedBy: .newlines).filter {
      !$0.trimmed.isEmpty && seen.insert($0.trimmed).inserted
    }
    return additions.isEmpty ? existing : appending(additions, to: existing)
  }

  static func appending(_ lines: [String], to text: String) -> String {
    text + (text.isEmpty || text.hasSuffix("\n") ? "" : "\n") + lines.joined(separator: "\n") + "\n"
  }
}

extension URL {
  var canonicalFile: URL { resolvingSymlinksInPath().standardizedFileURL }
}

// The dispatch source is immutable; the file stamp is protected by the lock.
final class VocabularyWatcher: @unchecked Sendable {
  private let source: DispatchSourceFileSystemObject
  private let url: URL
  private let changed: @Sendable () -> Void
  private let lock = NSLock()
  private var stamp: String?

  init?(url: URL, changed: @escaping @Sendable () -> Void) {
    let descriptor = open(url.deletingLastPathComponent().path, O_EVTONLY)
    guard descriptor >= 0 else { return nil }
    self.url = url
    self.changed = changed
    stamp = Self.fileStamp(url)
    source = DispatchSource.makeFileSystemObjectSource(
      fileDescriptor: descriptor, eventMask: [.write, .rename, .delete],
      queue: DispatchQueue(label: "com.adhishthite.tok.vocabulary-watch", qos: .utility))
    source.setEventHandler { [weak self] in self?.check() }
    source.setCancelHandler { close(descriptor) }
    source.resume()
  }

  func stop() { source.cancel() }
  deinit { source.cancel() }

  private func check() {
    let current = Self.fileStamp(url)
    let different = lock.withLock {
      defer { stamp = current }
      return current != stamp
    }
    if different { changed() }
  }

  private static func fileStamp(_ url: URL) -> String? {
    guard let values = try? FileManager.default.attributesOfItem(atPath: url.path),
      let modified = values[.modificationDate] as? Date, let size = values[.size] as? NSNumber
    else { return nil }
    return "\(modified.timeIntervalSince1970):\(size.int64Value)"
  }
}

@MainActor
enum FileDialogs {
  static func chooseVocabulary() -> URL? {
    let panel = NSOpenPanel()
    panel.title = "Add vocabulary from file"
    panel.message =
      "Choose a UTF-8 text file up to 1 MB. New lines are added to your existing vocabulary."
    panel.prompt = "Add vocabulary"
    return panel.runModal() == .OK ? panel.url : nil
  }

  static func save(as name: String, message: String) -> URL? {
    let panel = NSSavePanel()
    panel.nameFieldStringValue = name
    panel.message = message
    return panel.runModal() == .OK ? panel.url : nil
  }

  /// Selects the file in Finder, or its folder while the file does not exist yet.
  static func reveal(_ url: URL) {
    let exists = FileManager.default.fileExists(atPath: url.path)
    NSWorkspace.shared.activateFileViewerSelecting([exists ? url : url.deletingLastPathComponent()])
  }

  static func copy(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
  }
}
