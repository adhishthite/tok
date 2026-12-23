// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AppKit
import WebKit

// Renders Resources/TokIcon.svg into the macOS asset set. Run `make icon` after changing the SVG.
// WebKit draws it because AppKit's own SVG support ignores filters. The canvas has the exact pixel
// size of each representation, so the result does not depend on the scale of the current display.

struct IconError: LocalizedError {
  let errorDescription: String?
  init(_ message: String) { errorDescription = message }
}

@MainActor
final class IconRenderer: NSObject, WKNavigationDelegate {
  private let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 64, height: 64))
  private var loading: CheckedContinuation<Void, Error>?

  func load() async throws {
    webView.navigationDelegate = self
    try await withCheckedThrowingContinuation { continuation in
      loading = continuation
      webView.loadHTMLString("<!doctype html><title>Tok icon</title>", baseURL: nil)
    }
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    loading?.resume()
    loading = nil
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    loading?.resume(throwing: error)
    loading = nil
  }

  func webView(
    _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
    withError error: Error
  ) {
    loading?.resume(throwing: error)
    loading = nil
  }

  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    loading?.resume(throwing: IconError("The WebKit process stopped while loading."))
    loading = nil
  }

  func png(svg: String, pixels: Int) async throws -> Data {
    // The explicit width and height also drive the media queries that simplify small sizes.
    let sized = svg.replacingOccurrences(
      of: "viewBox=\"0 0 1024 1024\"",
      with: "viewBox=\"0 0 1024 1024\" width=\"\(pixels)\" height=\"\(pixels)\"")
    guard sized != svg else { throw IconError("TokIcon.svg must have viewBox 0 0 1024 1024.") }
    let script = """
      const image = new Image();
      image.src = "data:image/svg+xml;base64," + source;
      await image.decode();
      const canvas = document.createElement("canvas");
      canvas.width = canvas.height = pixels;
      canvas.getContext("2d").drawImage(image, 0, 0, pixels, pixels);
      return canvas.toDataURL("image/png").split(",")[1];
      """
    let result = try await webView.callAsyncJavaScript(
      script, arguments: ["source": Data(sized.utf8).base64EncodedString(), "pixels": pixels],
      contentWorld: .page)
    guard let base64 = result as? String, let data = Data(base64Encoded: base64),
      let bitmap = NSBitmapImageRep(data: data), bitmap.pixelsWide == pixels,
      bitmap.pixelsHigh == pixels,
      let center = bitmap.colorAt(x: pixels / 2, y: pixels / 2), center.alphaComponent > 0.99
    else { throw IconError("WebKit did not draw the \(pixels) pixel icon.") }
    return data
  }
}

@MainActor
func generate() async throws {
  let svg = try String(contentsOf: URL(fileURLWithPath: "Resources/TokIcon.svg"), encoding: .utf8)
  let output = URL(
    fileURLWithPath: "Resources/Assets.xcassets/AppIcon.appiconset", isDirectory: true)
  try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
  let renderer = IconRenderer()
  try await renderer.load()
  var images: [[String: String]] = []
  for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
      let filename = "icon_\(points)x\(points)@\(scale)x.png"
      let png = try await renderer.png(svg: svg, pixels: points * scale)
      try png.write(to: output.appendingPathComponent(filename))
      images.append([
        "idiom": "mac", "size": "\(points)x\(points)", "scale": "\(scale)x", "filename": filename,
      ])
    }
  }
  let manifest: [String: Any] = ["images": images, "info": ["author": "xcode", "version": 1]]
  try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
    .write(to: output.appendingPathComponent("Contents.json"))
}

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
Task { @MainActor in
  do {
    try await generate()
    print("Generated all 10 macOS AppIcon representations.")
    exit(0)
  } catch {
    FileHandle.standardError.write(Data("Icon generation failed: \(error)\n".utf8))
    exit(1)
  }
}
app.run()
