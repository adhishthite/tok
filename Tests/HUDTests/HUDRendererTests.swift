// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AppKit
import Metal
import XCTest

@testable import TokHUD

@MainActor final class HUDRendererTests: XCTestCase {
  private func settle(_ hud: FloatingHUD) {
    hud.presence.snap()
    hud.widthSpring.snap()
    hud.tick()
    CATransaction.flush()
  }

  func testPackedClampsAndRoundsEveryChannel() {
    XCTAssertEqual(HUDRenderer.packed(-0.01, 1.2, .nan, 0.5), SIMD4(0, 255, 0, 128))
    XCTAssertEqual(HUDRenderer.packed(.nan, .infinity, -.infinity, .nan), .zero)
    XCTAssertEqual(HUDRenderer.packed(1.1, -1, 2, -0.5), SIMD4(255, 0, 255, 0))
    XCTAssertEqual(HUDRenderer.packed(0, 0.5, 0.25, 1.1), SIMD4(0, 128, 64, 255))
  }

  func testZeroBoundsSkipRenderingAndClearBothRingPaths() throws {
    let renderer = HUDRenderer(frame: .zero)
    renderer.installPipeline(HUDRenderer.pipeline)
    let geometry = HUDGeometry(
      bounds: .zero, notch: renderer.notch, style: "slide", presence: 1, width: 330)
    renderer.render(geometry, state: .listening)
    XCTAssertNil(renderer.lastFrame)

    let ring = HoldRingView(frame: CGRect(x: 0, y: 0, width: 330, height: 52))
    ring.wantsLayer = true
    let shape = try XCTUnwrap(ring.layer as? CAShapeLayer)
    let glow = try XCTUnwrap(shape.sublayers?.first as? CAShapeLayer)
    for size in [CGSize.zero, CGSize(width: 6, height: 52), CGSize(width: 330, height: 6)] {
      ring.frame.size = CGSize(width: 330, height: 52)
      ring.resize(radius: 26)
      XCTAssertNotNil(shape.path)
      XCTAssertNotNil(glow.path)
      ring.frame.size = size
      ring.resize(radius: 26)
      XCTAssertNil(shape.path)
      XCTAssertNil(glow.path)
    }
  }

  func testMissingPipelineKeepsOpaquePlateAndListeningIcon() throws {
    let hud = FloatingHUD(reduceMotion: { true }, increaseContrast: { true })
    defer { hud.hostPanel.orderOut(nil) }
    hud.installPipeline(nil)
    hud.showListening()
    let plate = try XCTUnwrap(hud.renderer.layer?.sublayers?.first)
    XCTAssertFalse(plate is CAMetalLayer)
    XCTAssertEqual(plate.frame, hud.pillWrapper.frame)
    XCTAssertEqual(plate.backgroundColor?.alpha, 1)
    XCTAssertEqual(plate.borderWidth, 1)
    XCTAssertFalse(hud.indicators.icon.isHidden)
    XCTAssertNotNil(hud.indicators.icon.path)
    XCTAssertNil(hud.renderer.lastFrame)
  }

  func testControllerPrewarmsAndSubmitsLatestFrame() async throws {
    guard HUDRenderer.gpu != nil else { throw XCTSkip("Metal unavailable") }
    let controller = HUDController(configuration: .init())
    let hud = controller.hud
    defer {
      hud.stopTick()
      hud.hostPanel.orderOut(nil)
    }
    hud.showProcessing()
    settle(hud)
    XCTAssertFalse(hud.renderer.usesMetal)
    let deadline = ContinuousClock.now + .seconds(5)
    while !hud.renderer.usesMetal && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertTrue(hud.renderer.usesMetal)
    for width in [CGFloat(340), 390, 450] {
      hud.widthSpring.value = width
      hud.applyFrame()
    }
    let latest = try XCTUnwrap(hud.renderer.lastFrame)
    XCTAssertEqual(latest.pill.x, 225)
    while hud.renderer.lastSubmittedFrame != latest && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(hud.renderer.lastSubmittedFrame, latest)
  }

  func testPrewarmedPipelineReplacesVisibleFallbackWithoutATick() throws {
    guard let pipeline = HUDRenderer.pipeline else { throw XCTSkip("Metal unavailable") }
    let hud = FloatingHUD(reduceMotion: { true }, increaseContrast: { true })
    defer { hud.hostPanel.orderOut(nil) }
    hud.showListening()
    XCTAssertFalse(hud.indicators.icon.isHidden)
    hud.installPipeline(pipeline)
    let metal = try XCTUnwrap(hud.renderer.layer?.sublayers?.first as? CAMetalLayer)
    XCTAssertFalse(metal.presentsWithTransaction)
    XCTAssertTrue(metal.allowsNextDrawableTimeout)
    XCTAssertEqual(hud.renderer.lastFrame?.lighting.y, 1)
    XCTAssertTrue(hud.indicators.icon.isHidden)
    XCTAssertFalse(hud.isTicking)
  }

  func testDrawableTimeoutRetriesAndRemovesFallbackOnSuccess() async throws {
    guard let pipeline = HUDRenderer.pipeline else { throw XCTSkip("Metal unavailable") }
    final class DrawProbe: @unchecked Sendable {
      private let lock = NSLock()
      private var attempts = 0
      let secondAttemptGate = DispatchSemaphore(value: 0)
      var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return attempts
      }
      func draw() -> Bool {
        let attempt: Int
        lock.lock()
        attempts += 1
        attempt = attempts
        lock.unlock()
        if attempt == 1 { return false }
        _ = secondAttemptGate.wait(timeout: .now() + 2)
        return true
      }
    }
    let probe = DrawProbe()
    let hud = FloatingHUD(reduceMotion: { true }, increaseContrast: { true })
    defer {
      probe.secondAttemptGate.signal()
      hud.renderer.cancelPending()
      hud.hostPanel.orderOut(nil)
    }
    hud.showListening()
    let fallbackPlate = try XCTUnwrap(hud.renderer.layer?.sublayers?.first)
    XCTAssertFalse(fallbackPlate is CAMetalLayer)
    hud.renderer.drawFrame = { _, _, _ in probe.draw() }
    hud.installPipeline(pipeline)
    let expected = try XCTUnwrap(hud.renderer.lastFrame)
    let deadline = ContinuousClock.now + .seconds(2)
    while probe.count < 2 && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(2))
    }
    XCTAssertEqual(probe.count, 2, "stationary HUD should retry after drawable timeout")
    XCTAssertTrue(fallbackPlate.superlayer === hud.renderer.layer)
    XCTAssertEqual(fallbackPlate.frame, hud.pillWrapper.frame)
    XCTAssertEqual(fallbackPlate.backgroundColor?.alpha, 1)
    XCTAssertNil(hud.renderer.lastSubmittedFrame)
    probe.secondAttemptGate.signal()
    while (hud.renderer.lastSubmittedFrame != expected || fallbackPlate.superlayer != nil)
      && ContinuousClock.now < deadline
    {
      try await Task.sleep(for: .milliseconds(2))
    }
    XCTAssertEqual(hud.renderer.lastSubmittedFrame, expected)
    XCTAssertNil(fallbackPlate.superlayer)
  }

  func testCancelPendingInvalidatesScheduledDrawableRetry() async throws {
    guard let pipeline = HUDRenderer.pipeline else { throw XCTSkip("Metal unavailable") }
    final class DrawProbe: @unchecked Sendable {
      private let lock = NSLock()
      private var attempts = 0
      var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return attempts
      }
      func recordFailure() -> Bool {
        lock.lock()
        attempts += 1
        lock.unlock()
        return false
      }
    }
    let probe = DrawProbe()
    let hud = FloatingHUD(reduceMotion: { true }, increaseContrast: { true })
    defer {
      hud.renderer.cancelPending()
      hud.hostPanel.orderOut(nil)
    }
    hud.showListening()
    let fallbackPlate = try XCTUnwrap(hud.renderer.layer?.sublayers?.first)
    hud.renderer.drawFrame = { _, _, _ in probe.recordFailure() }
    hud.installPipeline(pipeline)
    let deadline = ContinuousClock.now + .seconds(2)
    while probe.count < 1 && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(2))
    }
    XCTAssertEqual(probe.count, 1)
    hud.renderer.cancelPending()
    try await Task.sleep(for: .milliseconds(80))
    XCTAssertEqual(probe.count, 1, "cancelPending must suppress scheduled retries")
    XCTAssertNil(hud.renderer.lastFrame)
    XCTAssertTrue(fallbackPlate.superlayer === hud.renderer.layer)
  }

  func testRetargetAndScreenChangesReplaceActiveDisplayLink() throws {
    let screens = NotificationCenter()
    let hud = FloatingHUD(reduceMotion: { false }, screenNotifications: screens)
    defer {
      hud.stopTick()
      hud.hostPanel.orderOut(nil)
    }
    let screen = try XCTUnwrap(
      NSScreen.screens.first { $0 !== hud.hostPanel.screen } ?? NSScreen.main)
    hud.showListening()
    let original = try XCTUnwrap(hud.displayLink)
    hud.retarget(to: screen)
    let moved = try XCTUnwrap(hud.displayLink)
    XCTAssertFalse(original === moved)
    XCTAssertEqual(moved.preferredFrameRateRange.maximum, 120)
    XCTAssertEqual(hud.hostPanel.frame.midX, screen.frame.midX, accuracy: 1)
    settle(hud)
    screens.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
    let refreshed = try XCTUnwrap(hud.displayLink)
    XCTAssertFalse(moved === refreshed)
    XCTAssertEqual(refreshed.preferredFrameRateRange.maximum, 30)
    hud.showProcessing()
    screens.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
    XCTAssertFalse(hud.isTicking)
  }

  func testNoSoftwareDrawing() {
    let selector = #selector(NSView.draw(_:))
    for view in [HUDRenderer.self, HUDIndicators.self, HoldRingView.self] as [NSView.Type] {
      XCTAssertEqual(
        class_getInstanceMethod(view, selector), class_getInstanceMethod(NSView.self, selector))
    }
    XCTAssertEqual(MemoryLayout<HUDRenderer.Uniforms>.stride, 64)
  }

  func testSettledStatesOnlyTickWhileRecording() {
    let hud = FloatingHUD(reduceMotion: { false })
    hud.showListening()
    XCTAssertEqual(hud.displayLink?.preferredFrameRateRange.maximum, 120)
    settle(hud)
    XCTAssertEqual(hud.displayLink?.preferredFrameRateRange.maximum, 30)
    XCTAssertTrue(hud.isTicking)
    hud.showProcessing()
    XCTAssertFalse(hud.isTicking)
    XCTAssertNotNil(hud.indicators.icon.animation(forKey: "spin"))
    hud.showCancelled()
    XCTAssertFalse(hud.isTicking)
    hud.showSuccess(text: "Done")
    XCTAssertFalse(hud.isTicking)
    XCTAssertNil(hud.indicators.icon.animation(forKey: "spin"))
    hud.showError(message: String(repeating: "Long message ", count: 6))
    XCTAssertTrue(hud.isTicking)
    settle(hud)
    XCTAssertFalse(hud.isTicking)
    hud.hide()
    settle(hud)
    XCTAssertFalse(hud.isTicking)
    XCTAssertFalse(hud.hostPanel.isVisible)
    XCTAssertNil(hud.renderer.lastFrame)
  }

  func testErrorPillTracksIntermediateAndSettledWidth() throws {
    guard let pipeline = HUDRenderer.pipeline else { throw XCTSkip("Metal unavailable") }
    let hud = FloatingHUD(reduceMotion: { false })
    hud.installPipeline(pipeline)
    hud.renderer.notch.width = 0
    hud.showListening()
    settle(hud)
    hud.showError(message: String(repeating: "Recovery instructions ", count: 5))
    for width in [CGFloat(390), 450, HUDMetrics.maxPillWidth] {
      hud.widthSpring.value = width
      hud.applyFrame()
      CATransaction.flush()
      let frame = try XCTUnwrap(hud.renderer.lastFrame)
      XCTAssertEqual(frame.screen.z, 0)
      XCTAssertEqual(CGFloat(frame.pill.x) * 2, width)
      XCTAssertEqual(hud.pillWrapper.frame.width, width)
    }
    hud.hide()
    settle(hud)
  }

  func testHideImmediatelySilencesEmitter() {
    let hud = FloatingHUD(reduceMotion: { false })
    hud.particlesEnabled = true
    hud.showListening(lockAfter: 2)
    settle(hud)
    XCTAssertGreaterThan(hud.renderer.emitter.birthRate, 0)
    hud.hide()
    XCTAssertEqual(hud.renderer.emitter.birthRate, 0)
    XCTAssertNil(hud.renderer.emitter.superlayer)
    settle(hud)
  }

  func testRecordingDisplayLinkDoesNotRetainHUD() {
    weak var previous: FloatingHUD?
    autoreleasepool {
      let hud = FloatingHUD(reduceMotion: { false })
      hud.showListening()
      previous = hud
      XCTAssertTrue(hud.isTicking)
    }
    XCTAssertNil(previous)
  }

  func testContrastAndMotionChangesRetainProcessingState() throws {
    var contrast = false
    var reduced = false
    let center = NotificationCenter()
    let hud = FloatingHUD(
      reduceMotion: { reduced }, accessibilityNotifications: center, increaseContrast: { contrast })
    hud.installPipeline(HUDRenderer.pipeline)
    hud.showProcessing()
    settle(hud)
    XCTAssertNotNil(hud.indicators.icon.animation(forKey: "spin"))
    contrast = true
    center.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    XCTAssertTrue(hud.renderer.opaquePlate)
    if hud.renderer.usesMetal {
      XCTAssertEqual(try XCTUnwrap(hud.renderer.lastFrame).lighting.y, 1)
    }
    reduced = true
    center.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    XCTAssertNil(hud.indicators.icon.animation(forKey: "spin"))
    XCTAssertFalse(hud.isTicking)
    reduced = false
    center.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    XCTAssertNotNil(hud.indicators.icon.animation(forKey: "spin"))
    XCTAssertFalse(hud.isTicking)
    hud.hide()
    settle(hud)
  }

  func testLockedIconAndRestingRingAreStableDuringAudio() throws {
    var reduced = true
    let center = NotificationCenter()
    let hud = FloatingHUD(reduceMotion: { reduced }, accessibilityNotifications: center)
    hud.showListening(lockAfter: 2)
    hud.showLocked()
    reduced = false
    center.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    let ring = try XCTUnwrap(hud.ring.layer as? CAShapeLayer)
    let icon = try XCTUnwrap(hud.indicators.icon.path)
    let path = try XCTUnwrap(ring.path)
    XCTAssertEqual(ring.strokeEnd, 1)
    XCTAssertEqual(ring.shadowOpacity, 0)
    XCTAssertEqual(ring.opacity, 0.45, accuracy: 0.001)
    for db in [-50.0, -10, -32] {
      hud.updateAudioLevel(db: db)
      hud.tick()
      XCTAssertTrue(hud.indicators.icon.path === icon)
      XCTAssertTrue(ring.path === path)
      XCTAssertNil(hud.indicators.icon.animation(forKey: "spin"))
    }
    hud.hide()
    settle(hud)
  }

  func testGPUPlateAndHaloCoverage() throws {
    guard let device = HUDRenderer.gpu else { throw XCTSkip("Metal unavailable") }
    let pipeline = try XCTUnwrap(HUDRenderer.pipeline)
    let queue = try XCTUnwrap(device.makeCommandQueue())
    let target = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .bgra8Unorm, width: 696, height: 188, mipmapped: false)
    target.storageMode = .shared
    target.usage = .renderTarget
    let texture = try XCTUnwrap(device.makeTexture(descriptor: target))
    let hud = FloatingHUD(reduceMotion: { true }, increaseContrast: { false })
    defer { hud.hide() }
    hud.installPipeline(pipeline)
    for notch in [CGFloat(0), 196] {
      hud.renderer.notch = CGSize(width: notch, height: 34)
      hud.showListening()
      var frame = try XCTUnwrap(hud.renderer.lastFrame)
      frame.screen.y = 1
      let pass = MTLRenderPassDescriptor()
      pass.colorAttachments[0].texture = texture
      pass.colorAttachments[0].storeAction = .store
      let command = try XCTUnwrap(queue.makeCommandBuffer())
      let encoder = try XCTUnwrap(command.makeRenderCommandEncoder(descriptor: pass))
      encoder.setRenderPipelineState(pipeline)
      encoder.setFragmentBytes(&frame, length: MemoryLayout.size(ofValue: frame), index: 0)
      encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
      encoder.endEncoding()
      command.commit()
      command.waitUntilCompleted()
      XCTAssertEqual(command.status, .completed)
      func pixel(_ x: Int, _ y: Int) -> SIMD4<UInt8> {
        var color = SIMD4<UInt8>.zero
        texture.getBytes(&color, bytesPerRow: 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
        return color
      }
      XCTAssertLessThan(pixel(0, 187).w, 2)
      XCTAssertGreaterThan(pixel(348, 74).w, 195)
      XCTAssertLessThan(pixel(348, 74).x, 20)
      XCTAssertGreaterThan(pixel(208, 64).x, 200, "Specular orb core")
      if notch > 0 {
        XCTAssertGreaterThan(pixel(348, 37).w, 100, "Notch spill")
      } else {
        XCTAssertGreaterThan(pixel(182, 74).w, 100, "Pill hairline")
        XCTAssertGreaterThan(pixel(348, 110).w, 10, "Underside halo")
      }
    }
  }
}
