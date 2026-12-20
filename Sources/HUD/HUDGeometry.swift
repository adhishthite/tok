// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AppKit

enum HUDMetrics {
  static let minPillWidth: CGFloat = 330, maxPillWidth: CGFloat = 520, pillHeight: CGFloat = 52
}

extension CGRect {
  func rounded(_ r: CGFloat) -> CGPath {
    CGPath(roundedRect: self, cornerWidth: r, cornerHeight: r, transform: nil)
  }
}

final class HUDPanel: NSPanel {
  weak var hud: FloatingHUD?
  @objc func tick(_ link: CADisplayLink) {
    guard let hud else { return link.invalidate() }
    hud.tick()
  }
  override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
    frameRect
  }
}

struct SpringChannel {
  var value: CGFloat = 0, velocity: CGFloat = 0, target: CGFloat = 0
  var stiffness: CGFloat
  var dampingRatio: CGFloat = 1, epsilon: CGFloat = 0.001
  var settled: Bool { abs(value - target) < epsilon && abs(velocity) < epsilon * 25 }
  mutating func step(_ dt: CGFloat) {
    guard !settled else { return }
    let damping = 2 * sqrt(stiffness) * dampingRatio
    let count = max(1, Int(ceil(dt * 120)))
    let h = dt / CGFloat(count)
    for _ in 0..<count {
      velocity -= (stiffness * (value - target) + damping * velocity) * h
      value += velocity * h
    }
    if settled { snap() }
  }
  mutating func snap() {
    (value, velocity) = (target, 0)
  }
}

struct HUDGeometry: Equatable {
  var rect: CGRect
  var radius, surface: CGFloat
  var content: CGFloat = 1

  init(bounds: CGRect, notch: CGSize, style: String, presence: CGFloat, width: CGFloat) {
    let p = max(0, presence)
    let w = min(max(width, HUDMetrics.minPillWidth), HUDMetrics.maxPillWidth)
    let h = HUDMetrics.pillHeight
    let bezel = bounds.maxY - notch.height
    let top = bezel - 14
    surface = min(1, p / 0.65)
    if style == "morph", notch.width > 0 {
      // Stretch from inside the notch, then peel the top edge away from the bezel.
      let stretch = min(1, p / 0.55)
      let detach = max(0, (p - 0.55) / 0.45)
      let bottom = bezel - (14 + h) * stretch
      let height = bounds.maxY + (top - bounds.maxY) * detach - bottom
      let span = notch.width + (w - notch.width) * stretch
      rect = CGRect(x: bounds.midX - span / 2, y: bottom, width: span, height: height)
      radius = min(height / 2, 14 + (h / 2 - 14) * stretch)
      content = min(1, max(0, (p - 0.7) / 0.3))
      surface = min(1, p / 0.12)
    } else {
      let scale = style == "bloom" ? 0.88 + 0.12 * p : 1
      let height = h * (style == "unfurl" ? 0.70 + 0.30 * p : scale)
      let lift: CGFloat = style == "drift" ? 4 : 10
      let travel = style == "bloom" || style == "unfurl" ? 0 : lift
      rect = CGRect(
        x: (bounds.width - w * scale) / 2, y: top - height + travel * (1 - p),
        width: w * scale, height: height)
      radius = height / 2
    }
  }
}
