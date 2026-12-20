// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AppKit
import Metal
import os

enum Palette {
  static let accent =
    NSColor(named: "TokAccent") ?? NSColor(displayP3Red: 0.37, green: 0.57, blue: 0.98, alpha: 1)
  static let accentLight = NSColor(displayP3Red: 0.48, green: 0.69, blue: 1, alpha: 1)
  static let accentDeep = NSColor(displayP3Red: 0.30, green: 0.43, blue: 0.86, alpha: 1)
  static let accentSoft = NSColor(displayP3Red: 0.68, green: 0.77, blue: 1, alpha: 1)
  static let success = NSColor.systemGreen, error = NSColor.systemRed, locked = accentLight
  static let white = NSColor.white, clear = NSColor.clear
  static let listeningInk = white.withAlphaComponent(0.55)
  static let fallbackPlate = NSColor(white: 0.045, alpha: 1)
  static let metalPlate = SIMD3<Float>(0.043, 0.043, 0.059)
  private static let listening = [accent, accentLight, accentSoft, accentDeep, accentSoft]
  private static let orb = [accentLight, accentDeep, accent, accentSoft]
  static func listeningColor(at t: CGFloat) -> NSColor { mix(listening, t, dwell: 0.6) }
  static func orbColor(at t: CGFloat) -> NSColor { mix(orb, t, dwell: 0) }
  private static func mix(_ colors: [NSColor], _ t: CGFloat, dwell: CGFloat) -> NSColor {
    let position = (t - floor(t)) * CGFloat(colors.count)
    let i = Int(position) % colors.count
    let f = max(0, (position - floor(position) - dwell) / (1 - dwell))
    let a = colors[i].usingColorSpace(.displayP3) ?? colors[i]
    guard f > 0 else { return a }
    let b = colors[(i + 1) % colors.count].usingColorSpace(.displayP3) ?? a
    let u = dwell > 0 ? f * f * (3 - 2 * f) : f
    func channel(_ x: CGFloat, _ y: CGFloat) -> CGFloat { x + (y - x) * u }
    return NSColor(
      displayP3Red: channel(a.redComponent, b.redComponent),
      green: channel(a.greenComponent, b.greenComponent),
      blue: channel(a.blueComponent, b.blueComponent), alpha: 1)
  }
}

@MainActor final class HUDRenderer: NSView {
  struct Uniforms: Equatable, Sendable {
    var pill, screen, lighting: SIMD4<Float>
    var tint, first, second, third: SIMD4<UInt8>
  }

  nonisolated static let gpu = MTLCreateSystemDefaultDevice()
  private nonisolated static let queue = gpu?.makeCommandQueue()
  nonisolated static let pipeline: MTLRenderPipelineState? = {
    guard let gpu, queue != nil else { return nil }
    do {
      let library = try gpu.makeLibrary(source: shader, options: nil)
      let descriptor = MTLRenderPipelineDescriptor()
      descriptor.vertexFunction = library.makeFunction(name: "triangle")
      descriptor.fragmentFunction = library.makeFunction(name: "hud")
      descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
      return try gpu.makeRenderPipelineState(descriptor: descriptor)
    } catch {
      Logger(subsystem: "com.adhishthite.tok", category: "hud").error("Metal: \(error)")
      return nil
    }
  }()

  nonisolated static func prewarm() -> MTLRenderPipelineState? { pipeline }

  private var activePipeline: MTLRenderPipelineState?
  var usesMetal: Bool { activePipeline != nil }
  private var submitting = false
  private var hasPresentedMetal = false
  private var renderGeneration: UInt64 = 0
  private var retryCount = 0
  private var retryWorkItem: DispatchWorkItem?
  private static let maxDrawableRetries = 3
  private static let drawableRetryDelay: TimeInterval = 0.016
  var drawFrame: @Sendable (Uniforms, CAMetalLayer, MTLRenderPipelineState) -> Bool =
    HUDRenderer.draw
  private(set) var lastFrame: Uniforms?
  private(set) var lastSubmittedFrame: Uniforms?
  private let metal = CAMetalLayer(), fallback = CALayer()
  let emitter = CAEmitterLayer(), ripple = CAShapeLayer()
  var notch = CGSize(width: 0, height: 34)
  var opaquePlate = false
  var phase: CGFloat = 0, audio: CGFloat = 0

  override init(frame: CGRect) {
    super.init(frame: frame)
    wantsLayer = true
    // Never wait on the lazy pipeline initializer if the first turn races prewarming.
    layer?.addSublayer(fallback)
  }
  required init?(coder: NSCoder) { fatalError() }

  func installPipeline(_ pipeline: MTLRenderPipelineState?) {
    guard let pipeline, !usesMetal else { return }
    activePipeline = pipeline
    metal.device = pipeline.device
    metal.colorspace = CGColorSpace(name: CGColorSpace.displayP3)
    metal.isOpaque = false
    metal.presentsWithTransaction = false
    metal.allowsNextDrawableTimeout = true
    hasPresentedMetal = false
    // Keep fallback visible underneath until the first Metal presentation succeeds,
    // while keeping CAMetalLayer at index 0.
    layer?.insertSublayer(metal, at: 0)
  }

  func cancelPending() {
    lastFrame = nil
    renderGeneration &+= 1
    retryCount = 0
    retryWorkItem?.cancel()
    retryWorkItem = nil
  }

  private func updateFallback(_ geometry: HUDGeometry, base: CGFloat, tint: NSColor) {
    fallback.frame = geometry.rect
    fallback.cornerRadius = geometry.radius
    fallback.backgroundColor = Palette.fallbackPlate.withAlphaComponent(base).cgColor
    fallback.borderColor = tint.cgColor
    fallback.borderWidth = 1
  }

  static func packed(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat) -> SIMD4<UInt8> {
    func byte(_ value: CGFloat) -> UInt8 {
      let clamped = value.isFinite ? min(1, max(0, value)) : 0
      return UInt8((clamped * 255).rounded())
    }
    return SIMD4(byte(r), byte(g), byte(b), byte(a))
  }

  func render(_ geometry: HUDGeometry, state: HUDState) {
    let scale = window?.backingScaleFactor ?? 1
    guard bounds.width > 0, bounds.height > 0, scale > 0 else {
      cancelPending()
      return
    }
    let rect = geometry.rect
    let tint =
      state == .success || state == .error ? state.color : Palette.listeningColor(at: phase * 0.072)
    let energy = state.recording ? 0.30 + 0.70 * audio : 0.55
    let base: CGFloat = opaquePlate ? 1 : (notch.width > 0 ? 0.97 : 0.80)
    if !hasPresentedMetal {
      updateFallback(geometry, base: base, tint: tint)
    }
    guard let pipeline = activePipeline else { return }
    let angle = state == .listening ? (phase * 0.6).truncatingRemainder(dividingBy: 1) : 0
    func packed(_ color: NSColor) -> SIMD4<UInt8> {
      let c = color.usingColorSpace(.displayP3) ?? Palette.accentLight
      return Self.packed(c.redComponent, c.greenComponent, c.blueComponent, geometry.content)
    }
    func lobe(_ index: CGFloat) -> SIMD4<UInt8> {
      state == .listening ? packed(Palette.orbColor(at: angle + index / 3)) : .zero
    }
    let frame = Uniforms(
      pill: SIMD4(
        Float(rect.width / 2), Float(rect.height / 2), Float(geometry.radius),
        Float(bounds.height - rect.midY)),
      screen: SIMD4(Float(bounds.midX), Float(scale), Float(notch.width / 2), Float(notch.height)),
      lighting: SIMD4(
        Float(energy), Float(base), state == .listening ? Float(audio) : -1, Float(angle)),
      tint: packed(tint), first: lobe(0), second: lobe(1), third: lobe(2))
    guard frame != lastFrame else { return }
    retryWorkItem?.cancel()
    retryWorkItem = nil
    retryCount = 0
    lastFrame = frame
    if !submitting { submit(frame, pipeline: pipeline) }
  }

  private func submit(_ frame: Uniforms, pipeline: MTLRenderPipelineState) {
    let scale = CGFloat(frame.screen.y)
    let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
    guard size.width > 0, size.height > 0, scale > 0 else { return }
    if metal.drawableSize != size || metal.frame != bounds || metal.contentsScale != scale {
      CATransaction.immediate {
        metal.frame = bounds
        metal.contentsScale = scale
        metal.drawableSize = size
      }
    }
    // Keep nextDrawable() off-main with single-flight coalescing so the latest tick wins.
    let gen = renderGeneration
    let drawFn = drawFrame
    submitting = true
    nonisolated(unsafe) let surface = metal
    DispatchQueue.global(qos: .userInteractive).async { [weak self] in
      let submitted = autoreleasepool {
        drawFn(frame, surface, pipeline)
      }
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        self.submitting = false
        if submitted {
          self.lastSubmittedFrame = frame
          self.retryCount = 0
          if !self.hasPresentedMetal {
            self.hasPresentedMetal = true
            self.fallback.removeFromSuperlayer()
          }
        }
        if let latest = self.lastFrame,
          latest != frame || (!submitted && gen != self.renderGeneration)
        {
          self.retryCount = 0
          self.submit(latest, pipeline: pipeline)
        } else if !submitted {
          if gen == self.renderGeneration, self.lastFrame == frame,
            self.retryCount < Self.maxDrawableRetries
          {
            self.retryCount += 1
            self.retryWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
              guard let self else { return }
              self.retryWorkItem = nil
              guard self.renderGeneration == gen, self.lastFrame == frame, !self.submitting,
                let p = self.activePipeline
              else { return }
              self.submit(frame, pipeline: p)
            }
            self.retryWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.drawableRetryDelay, execute: item)
          } else if gen == self.renderGeneration {
            self.lastFrame = nil
          }
        }
      }
    }
  }

  private nonisolated static func draw(
    _ uniforms: Uniforms, on metal: CAMetalLayer, pipeline: MTLRenderPipelineState
  ) -> Bool {
    guard let drawable = metal.nextDrawable(), let command = queue?.makeCommandBuffer()
    else { return false }
    var frame = uniforms
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = drawable.texture
    pass.colorAttachments[0].storeAction = .store
    guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return false }
    encoder.setRenderPipelineState(pipeline)
    encoder.setFragmentBytes(&frame, length: MemoryLayout<Uniforms>.stride, index: 0)
    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    encoder.endEncoding()
    command.present(drawable)
    command.commit()
    return true
  }

  // Top-origin points, premultiplied Display P3. The same distance shades both sides of the glass.
  private nonisolated static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct Frame { float4 pill, screen, light; uchar4 tint, lobes[3]; };
    vertex float4 triangle(uint i [[vertex_id]]) {
      return float4(i == 1 ? 3. : -1., i == 2 ? 3. : -1., 0., 1.);
    }
    float box(float2 p, float2 extent, float r) {
      float2 q = abs(p) - extent + r;
      return length(max(q, 0.f)) + min(max(q.x,q.y),0.f) - r;
    }
    float gaussian(float d, float sigma) { return exp(-d*d/(2*sigma*sigma)); }
    float over(float a, float b) { return a + b*(1-a); }
    float4 paint(float3 rgb, float a) { return float4(rgb*a,a); }
    fragment float4 hud(float4 pixel [[position]], constant Frame& u [[buffer(0)]]) {
      float2 p = pixel.xy/u.screen.y - float2(u.screen.x,0);
      float2 q = p - float2(0,u.pill.w);
      float2 halfSize = u.pill.xy, notch = u.screen.zw;
      float e = u.light.x, aa = 0.5/u.screen.y;
      float3 tint = float3(u.tint.xyz)/255;
      float d = box(q,halfSize,u.pill.z);
      float edge = smoothstep(-aa,aa,d), a = 0, rim = 0, dist = d;
      float width = 6+6*e, sigma = 11+8*e;
      if (notch.x > 0) {
        float2 b = float2(abs(p.x),p.y) - notch;
        float x = b.x-2.5;
        dist = box(p,notch+2.5,16.5);
        if (p.y < 8.5) {
          dist = x < 8.5 ? 8.5-length(float2(x,p.y)-8.5) : length(float2(x-8.5,p.y));
        }
        float t = length(float2(p.x,b.y)/float2(notch.x+46,38+28*e));
        if (b.y >= 0) a = (.26+.30*e)*max(0.f,t<.45 ? 1-.65*t/.45 : .35*(1-t)/.55);
        a = over(a,(.25+.15*e)*(1-smoothstep(-aa,aa,abs(dist)-.175*width)));
        float v = saturate(.5+.5*q.y/halfSize.y);
        rim = (.04+.12*(1-v)+.24*max(.5-v,0.f))*smoothstep(-1-aa,-1+aa,d);
      } else {
        float spread = 10+6*e;
        float flank = box(q-float2(0,8),halfSize+spread*float2(1,.4),halfSize.y+.4*spread);
        a = (.28+.22*e)*(8+6*e)*gaussian(flank,15+7*e)/(2.5066*(15+7*e));
        a = over(a,(.55+.30*e)*(1-smoothstep(1-aa,1+aa,d)));
        a = over(a,(.30+.25*e)*gaussian(max(0.f,d-width*.25),1.5));
      }
      a = over(a,(.40+.25*e)*width*gaussian(dist,sigma)/(2.5066*sigma));
      a = over(a,(.50+.25*e)*width*gaussian(dist,sigma*.5)/(1.2533*sigma));
      float4 plate = paint(float3(\(Palette.metalPlate.x),\(Palette.metalPlate.y),\(Palette.metalPlate.z)),u.light.y);
      plate = mix(plate,float4(1),rim);
      if (notch.x == 0) plate = mix(plate,float4(tint,1),(.22+.18*e)*.32*gaussian(d,2.5));
      float2 orb = q + float2(halfSize.x-25,halfSize.y-16);
      float level = u.light.z;
      if (level >= 0 && all(abs(orb) <= 9.f)) {
        float4 light = plate;
        for (int i=0;i<3;i++) {
          float theta = 6.2831853*(u.light.w+i/3.f);
          float2 center = (2+2*level)*float2(cos(theta),-sin(theta));
          float lobe = saturate(1-length(orb-center)/(6+2.8*level));
          light = mix(light,float4(float3(u.lobes[i].xyz)/255,1),.85*lobe);
        }
        float core = over(.95*(1-smoothstep(2-aa,2+aa,length(orb))),.4*gaussian(length(orb),2));
        plate = mix(plate,mix(light,float4(1),core),float(u.tint.w)/255);
      }
      return mix(plate,paint(tint,a),edge);
    }
    """
}
