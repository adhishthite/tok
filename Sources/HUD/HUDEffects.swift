// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AppKit

enum HUDState {
  case idle, starting, listening, locked, processing, cancelled, success, error
  var recording: Bool { self == .listening || self == .locked }
  var color: NSColor {
    switch self {
    case .success: Palette.success
    case .error: Palette.error
    case .locked: Palette.locked
    case .listening: Palette.listeningInk
    default: Palette.accentLight
    }
  }
}

extension CATransaction {
  static func immediate(_ changes: () -> Void) {
    begin()
    setDisableActions(true)
    changes()
    commit()
  }
}

final class HoldRingView: NSView {
  private let glow = CAShapeLayer()
  override func makeBackingLayer() -> CALayer {
    let ring = CAShapeLayer()
    for stroke in [ring, glow] {
      stroke.fillColor = nil
      stroke.lineCap = .round
      stroke.strokeEnd = 0
    }
    glow.opacity = 0.22
    ring.addSublayer(glow)
    return ring
  }
  func resize(radius: CGFloat) {
    let shape = layer as? CAShapeLayer
    guard bounds.width > 6, bounds.height > 6 else {
      shape?.path = nil
      glow.path = nil
      return
    }
    let b = bounds.insetBy(dx: 3, dy: 3)
    let path = CGMutablePath()
    let top = CGPoint(x: b.midX, y: b.maxY)
    path.move(to: top)
    let corners = [
      CGPoint(x: b.maxX, y: b.maxY), CGPoint(x: b.maxX, y: b.minY),
      CGPoint(x: b.minX, y: b.minY), CGPoint(x: b.minX, y: b.maxY), top,
    ]
    for (a, b) in zip(corners, corners.dropFirst()) {
      path.addArc(tangent1End: a, tangent2End: b, radius: max(0, radius - 3))
    }
    path.closeSubpath()
    glow.frame = bounds
    glow.path = path
    shape?.path = path
  }

  func update(progress: CGFloat, pulse: CGFloat? = nil) {
    guard let ring = layer as? CAShapeLayer else { return }
    let color = pulse == nil ? Palette.orbColor(at: progress * 0.75) : Palette.locked
    ring.opacity = Float(pulse.map { 0.45 + 0.55 * $0 } ?? max(0.85, progress))
    for stroke in [ring, glow] {
      stroke.strokeEnd = progress
      stroke.lineWidth = (stroke === ring ? 2.5 : 6) + 2 * (pulse ?? 0)
      stroke.strokeColor = color.cgColor
    }
  }
}

final class HUDIndicators: NSView {
  let icon = CAShapeLayer()
  private let bars = (0..<4).map { _ in CALayer() }
  private var levels = Array(repeating: CGFloat(0.12), count: 4)
  override init(frame: CGRect) {
    super.init(frame: frame)
    wantsLayer = true
    icon.bounds = CGRect(x: 0, y: 0, width: 18, height: 18)
    (icon.lineCap, icon.lineJoin, icon.lineWidth) = (.round, .round, 2.2)
    (icon.shadowRadius, icon.shadowOffset, icon.shadowOpacity) = (3, .zero, 0.85)
    layer?.addSublayer(icon)
    for (i, bar) in bars.enumerated() {
      bar.backgroundColor = Palette.orbColor(at: CGFloat(i) * 0.07).cgColor
      bar.cornerRadius = 1.5
      bar.shadowColor = bar.backgroundColor
      (bar.shadowRadius, bar.shadowOffset, bar.shadowOpacity) = (2, .zero, 0.6)
      layer?.addSublayer(bar)
    }
    level(nil)
  }
  required init?(coder: NSCoder) { fatalError() }
  func resize() {
    icon.position = CGPoint(x: 25, y: bounds.height - 16)
    for (i, bar) in bars.enumerated() {
      bar.position = CGPoint(x: bounds.width - 41 + CGFloat(i) * 6, y: bounds.height - 18)
    }
  }
  func level(_ value: CGFloat?) {
    for (i, gain) in [CGFloat(0.65), 1, 0.92, 0.6].enumerated() {
      levels[i] = value.map { levels[i] * 0.25 + max(0.08, $0) * gain * 0.75 } ?? 0.12
      let h = max(4, levels[i] * 12)
      let bar = bars[i]
      guard abs(h - bar.bounds.height) > 0.05 else { continue }
      bar.bounds = CGRect(x: 0, y: 0, width: 3, height: h)
      bar.shadowPath = bar.bounds.rounded(1.5)
    }
  }

  func show(_ state: HUDState, reduced: Bool, usesMetal: Bool) {
    icon.removeAllAnimations()
    icon.isHidden = state == .idle || (state == .listening && usesMetal)
    guard !icon.isHidden else { return }
    let path = CGMutablePath()
    let fill = state == .locked || state == .error || state == .listening
    switch state {
    case .success:
      path.addLines(between: [
        CGPoint(x: 4.5, y: 8.5), CGPoint(x: 7.5, y: 5.5), CGPoint(x: 13.5, y: 12.5),
      ])
    case .error:
      path.addLines(between: [CGPoint(x: 9, y: 15), CGPoint(x: 15, y: 3), CGPoint(x: 3, y: 3)])
    case .locked:
      path.addRoundedRect(
        in: CGRect(x: 4, y: 3, width: 10, height: 7.5), cornerWidth: 2, cornerHeight: 2)
      let arch = CGMutablePath()
      arch.move(to: CGPoint(x: 5.8, y: 10))
      arch.addArc(
        center: CGPoint(x: 9, y: 12.1), radius: 3.2, startAngle: .pi, endAngle: 0, clockwise: true)
      arch.addLine(to: CGPoint(x: 12.2, y: 10))
      path.addPath(
        arch.copy(strokingWithWidth: 2, lineCap: .round, lineJoin: .round, miterLimit: 1))
    case .listening:
      path.addEllipse(in: icon.bounds.insetBy(dx: 3, dy: 3))
    default:
      path.addArc(
        center: CGPoint(x: 9, y: 9), radius: 6.8, startAngle: 0, endAngle: 1.5 * .pi,
        clockwise: false)
      if !reduced {
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.byValue = 2 * Double.pi
        spin.duration = 1 / 1.8
        spin.repeatCount = .infinity
        icon.add(spin, forKey: "spin")
      }
    }
    icon.path = path
    icon.fillColor = fill ? state.color.cgColor : nil
    icon.strokeColor = fill ? nil : state.color.cgColor
    icon.shadowColor = state.color.cgColor
    icon.shadowPath =
      fill
      ? path : path.copy(strokingWithWidth: 2.2, lineCap: .round, lineJoin: .round, miterLimit: 1)
  }
}

extension HUDRenderer {
  func particles(_ active: Bool, rect: CGRect) {
    guard active else {
      emitter.birthRate = 0
      return
    }
    if emitter.superlayer == nil {
      let cell = CAEmitterCell()
      cell.contents = Self.mote
      cell.birthRate = 10
      (cell.lifetime, cell.lifetimeRange) = (1.4, 0.4)
      (cell.velocity, cell.velocityRange) = (26, 12)
      (cell.emissionLongitude, cell.emissionRange) = (-.pi / 2, 0.35)
      cell.yAcceleration = -28
      (cell.scale, cell.scaleRange) = (0.30, 0.15)
      cell.alphaSpeed = -0.8
      cell.color = Palette.listeningInk.cgColor
      emitter.emitterShape = .line
      emitter.emitterCells = [cell]
      layer?.addSublayer(emitter)
    }
    let y = notch.width > 0 ? bounds.height - notch.height : rect.minY
    emitter.frame = bounds
    emitter.emitterPosition = CGPoint(x: bounds.midX, y: y - 4)
    emitter.emitterSize = CGSize(
      width: notch.width > 0 ? notch.width * 0.8 : rect.width * 0.7, height: 2)
    emitter.birthRate = Float(0.35 + 0.65 * audio)
  }
  private static let mote: CGImage? = {
    let space = CGColorSpaceCreateDeviceRGB()
    guard
      let ctx = CGContext(
        data: nil, width: 12, height: 12, bitsPerComponent: 8, bytesPerRow: 0, space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
      let gradient = CGGradient(
        colorsSpace: space, colors: [Palette.white.cgColor, Palette.clear.cgColor] as CFArray,
        locations: nil)
    else { return nil }
    let center = CGPoint(x: 6, y: 6)
    ctx.drawRadialGradient(
      gradient, startCenter: center, startRadius: 0, endCenter: center, endRadius: 6, options: [])
    return ctx.makeImage()
  }()

  func stopMotion() {
    CATransaction.immediate { emitter.birthRate = 0 }
    emitter.removeFromSuperlayer()
    ripple.removeAllAnimations()
    ripple.removeFromSuperlayer()
  }

  func celebrate(_ pill: CGRect) {
    func outline(_ outset: CGFloat) -> CGPath {
      if notch.width == 0 {
        let rect = pill.insetBy(dx: -outset, dy: -outset)
        return rect.rounded(rect.height / 2)
      }
      let r = outset + 2.5
      let b = CGRect(
        x: bounds.midX - notch.width / 2 - r, y: bounds.maxY - notch.height - r,
        width: notch.width + 2 * r, height: notch.height + r)
      let path = CGMutablePath()
      let top = 6 + r
      path.move(to: CGPoint(x: b.minX - top, y: b.maxY))
      path.addQuadCurve(
        to: CGPoint(x: b.minX, y: b.maxY - top), control: CGPoint(x: b.minX, y: b.maxY))
      path.addArc(tangent1End: b.origin, tangent2End: CGPoint(x: b.maxX, y: b.minY), radius: 14 + r)
      path.addArc(
        tangent1End: CGPoint(x: b.maxX, y: b.minY), tangent2End: CGPoint(x: b.maxX, y: b.maxY),
        radius: 14 + r)
      path.addQuadCurve(
        to: CGPoint(x: b.maxX + top, y: b.maxY), control: CGPoint(x: b.maxX, y: b.maxY))
      return path
    }
    ripple.frame = bounds
    ripple.contentsScale = window?.backingScaleFactor ?? 1
    ripple.fillColor = nil
    ripple.strokeColor = Palette.success.cgColor
    ripple.opacity = 0
    ripple.path = outline(notch.width > 0 ? 19.5 : 18)
    layer?.addSublayer(ripple)
    let group = CAAnimationGroup()
    group.duration = 0.55
    group.timingFunction = CAMediaTimingFunction(name: .easeOut)
    group.animations = ["path": outline(0) as Any, "opacity": 0.9, "lineWidth": 3].map {
      key, value in
      let animation = CABasicAnimation(keyPath: key)
      animation.fromValue = value
      animation.duration = group.duration
      return animation
    }
    ripple.add(group, forKey: "successRipple")
  }
}
