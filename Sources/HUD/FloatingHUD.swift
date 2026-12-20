// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AppKit
import os

@MainActor final class FloatingHUD: NSObject {
  let hostPanel = HUDPanel(
    contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
    defer: false)
  let hostView = NSView(), pillWrapper = NSView(), renderer = HUDRenderer(frame: .zero)
  let indicators = HUDIndicators(frame: .zero), ring = HoldRingView()
  private let material = NSVisualEffectView()
  private let header = NSTextField(labelWithString: ""),
    transcript = NSTextField(labelWithString: "")
  private let motionReduced, contrastIncreased: () -> Bool
  private static let minWidth = HUDMetrics.minPillWidth
  private let accessibility, screens: NotificationCenter
  private var reduced: Bool
  private var displayID: CGDirectDisplayID?
  private var geometry: HUDGeometry?
  private var state = HUDState.idle
  private(set) var displayLink: CADisplayLink?
  private var lockAfter: TimeInterval?
  private var lastTickTime = 0.0, listenStart = 0.0, hintUntil = 0.0
  private var deferred: String?
  private var deferredProcessingStatus: String?
  var currentHeaderText: String { header.attributedStringValue.string }
  private var lockPulse = SpringChannel(stiffness: 90)
  var presence = SpringChannel(stiffness: 420)
  var widthSpring = SpringChannel(
    value: minWidth, target: minWidth, stiffness: 380,
    dampingRatio: 0.86, epsilon: 0.05)
  var hideWorkItem: DispatchWorkItem?
  var isTicking: Bool { displayLink != nil }
  var shownTarget: Bool { presence.target == 1 }
  var hotkeyMode = "push_to_talk", shortcutLabel = "Fn", revealStyle = "slide"
  private var placeholder: String {
    hotkeyMode == "toggle"
      ? "Speak, then press \(shortcutLabel) to paste" : "Speak, then release to paste"
  }
  private let hint = "Release the key. Press again to finish."
  private var privateWord = ""
  private(set) var currentTranscriptText = ""
  var particlesEnabled = true {
    didSet { if oldValue != particlesEnabled { applyFrame(force: true) } }
  }
  var privacyMode = false {
    didSet {
      guard privacyMode, !oldValue else { return }
      deferred = nil
      transcript.layer?.removeAllAnimations()
      write(privateWord, alpha: 0.85)
      resize(Self.minWidth)
    }
  }

  init(
    reduceMotion: @escaping () -> Bool = {
      NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    },
    accessibilityNotifications: NotificationCenter = NSWorkspace.shared.notificationCenter,
    screenNotifications: NotificationCenter = .default,
    increaseContrast: @escaping () -> Bool = {
      NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    }
  ) {
    (motionReduced, contrastIncreased) = (reduceMotion, increaseContrast)
    reduced = reduceMotion()
    renderer.opaquePlate = increaseContrast()
    (screens, accessibility) = (screenNotifications, accessibilityNotifications)
    super.init()
    hostPanel.hud = self
    hostPanel.level = .screenSaver
    hostPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
    hostPanel.isOpaque = false
    hostPanel.backgroundColor = Palette.clear
    hostPanel.hasShadow = false
    hostPanel.ignoresMouseEvents = true
    hostPanel.contentView = hostView
    hostView.wantsLayer = true
    for view in [pillWrapper, renderer, indicators] {
      view.wantsLayer = true
      hostView.addSubview(view)
    }
    pillWrapper.layer?.masksToBounds = false
    pillWrapper.layer?.shadowRadius = 16
    pillWrapper.layer?.shadowOffset = CGSize(width: 0, height: -8)
    material.material = .hudWindow
    material.blendingMode = .behindWindow
    material.state = .active
    material.appearance = NSAppearance(named: .darkAqua)
    material.wantsLayer = true
    material.layer?.masksToBounds = true
    pillWrapper.addSubview(material)
    indicators.layer?.masksToBounds = true
    for view in [header, transcript, ring] {
      view.wantsLayer = true
      indicators.addSubview(view)
    }
    screens.addObserver(
      self, selector: #selector(layoutScreen),
      name: NSApplication.didChangeScreenParametersNotification, object: nil)
    accessibility.addObserver(
      self, selector: #selector(optionsChanged),
      name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    layoutScreen()
  }
  isolated deinit {
    stopTick()
    hostPanel.orderOut(nil)
    screens.removeObserver(self)
    accessibility.removeObserver(self)
  }

  func retarget(to screen: NSScreen) {
    let id = FocusScreenResolver.displayID(of: screen)
    guard displayID != id else { return }
    displayID = id
    layoutScreen()
    Logger(subsystem: "com.adhishthite.tok", category: "hud").debug(
      "Following focus to \(screen.localizedName, privacy:.private)")
  }
  @objc private func layoutScreen() {
    // refresh() schedules a new link against the updated panel if motion is active.
    stopTick()
    let target = NSScreen.screens.first { FocusScreenResolver.displayID(of: $0) == displayID }
    if target == nil { displayID = nil }
    guard let screen = target ?? NSScreen.main ?? NSScreen.screens.first else { return }
    var notch = CGSize(width: 0, height: 34)
    if let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
      notch = CGSize(width: right.minX - left.maxX, height: left.height)
    }
    renderer.notch = notch
    let size = CGSize(
      width: HUDMetrics.maxPillWidth + 176, height: notch.height + 14 + HUDMetrics.pillHeight + 88)
    let origin = CGPoint(x: screen.frame.midX - size.width / 2, y: screen.frame.maxY - size.height)
    hostPanel.setFrame(CGRect(origin: origin, size: size), display: false)
    renderer.frame = hostView.bounds
    geometry = nil
    refresh()
  }
  func installPipeline(_ pipeline: MTLRenderPipelineState?) {
    CATransaction.immediate {
      renderer.installPipeline(pipeline)
      guard renderer.usesMetal, state != .idle else { return }
      if state == .listening { indicators.icon.isHidden = true }
      applyFrame(force: true)
    }
  }
  @objc private func optionsChanged() {
    renderer.opaquePlate = contrastIncreased()
    reduced = motionReduced()
    refresh()
  }
  private func refresh() {
    material.isHidden = renderer.opaquePlate || renderer.notch.width > 0
    if reduced {
      for view in [hostView, header, transcript] { view.layer?.removeAllAnimations() }
      renderer.stopMotion()
      hintUntil = 0
      flushHint()
      presence.snap()
      widthSpring.snap()
      lockPulse.snap()
    }
    CATransaction.immediate {
      indicators.show(state, reduced: reduced, usesMetal: renderer.usesMetal)
      if state != .locked { indicators.level(nil) }
      updateRing()
    }
    applyFrame(force: true)
    schedule()
  }

  private var moving: Bool { !presence.settled || !widthSpring.settled || !lockPulse.settled }
  private func schedule() {
    if !moving && !shownTarget {
      renderer.cancelPending()
      hostPanel.orderOut(nil)
      state = .idle
    }
    guard !reduced && (moving || (shownTarget && state.recording)) else { return stopTick() }
    let rate: Float = moving ? 120 : 30
    if displayLink == nil {
      lastTickTime = CACurrentMediaTime()
      displayLink = hostPanel.displayLink(target: hostPanel, selector: #selector(HUDPanel.tick(_:)))
      displayLink?.add(to: .main, forMode: .common)
    }
    if displayLink?.preferredFrameRateRange.maximum != rate {
      displayLink?.preferredFrameRateRange = CAFrameRateRange(
        minimum: min(60, rate), maximum: rate, preferred: rate)
    }
  }
  func stopTick() {
    displayLink?.invalidate()
    displayLink = nil
  }

  func tick() {
    let now = CACurrentMediaTime()
    let dt = min(0.05, max(0, now - lastTickTime))
    lastTickTime = now
    presence.step(dt)
    widthSpring.step(dt)
    if state.recording && shownTarget {
      renderer.phase += dt
      if !lockPulse.settled || lockAfter != nil {
        lockPulse.step(dt)
        CATransaction.immediate { updateRing() }
      }
      flushHint()
    }
    applyFrame(force: state.recording && shownTarget)
    schedule()
  }
  private func flushHint() {
    guard let deferred, CACurrentMediaTime() >= hintUntil else { return }
    self.deferred = nil
    updateLiveText(deferred)
  }
  private func updateRing() {
    let elapsed = CACurrentMediaTime() - listenStart
    let progress = lockAfter.flatMap { $0 > 0 && !reduced ? min(1, elapsed / $0) : nil } ?? 0
    ring.update(
      progress: state == .locked ? 1 : progress, pulse: state == .locked ? lockPulse.value : nil)
  }

  func applyFrame(force: Bool = false) {
    let g = HUDGeometry(
      bounds: hostView.bounds, notch: renderer.notch, style: revealStyle, presence: presence.value,
      width: widthSpring.value)
    guard force || geometry != g else { return }
    CATransaction.immediate {
      if geometry != g {
        let b = CGRect(origin: .zero, size: g.rect.size)
        let physical = renderer.notch.width > 0
        pillWrapper.frame = g.rect
        indicators.frame = g.rect
        if geometry?.rect.size != b.size || geometry?.radius != g.radius {
          pillWrapper.layer?.shadowPath = b.rounded(g.radius)
          material.frame = b
          material.layer?.cornerRadius = g.radius
          indicators.layer?.cornerRadius = g.radius
          indicators.layer?.cornerCurve = physical ? .continuous : .circular
          indicators.resize()
          header.frame = CGRect(x: 38, y: b.height - 25, width: 230, height: 16)
          transcript.frame = CGRect(x: 16, y: b.height - 45, width: b.width - 32, height: 20)
          ring.frame = b
          ring.resize(radius: g.radius)
        }
        pillWrapper.layer?.shadowOpacity = physical ? 0.55 : 0
        indicators.alphaValue = g.content
        hostView.alphaValue = g.surface
        geometry = g
      }
      if state != .idle { renderer.render(g, state: state) }
      renderer.particles(
        particlesEnabled && shownTarget && state.recording && !reduced, rect: g.rect)
    }
  }
  func updateAudioLevel(db: Double) {
    guard shownTarget, state.recording else { return }
    renderer.audio = min(1, max(0, (db + 55) / 45))
    CATransaction.immediate { indicators.level(renderer.audio) }
  }

  private func setHeader(_ text: String, color: NSColor) {
    header.attributedStringValue = NSAttributedString(
      string: text.uppercased(),
      attributes: [
        .font: NSFont.systemFont(ofSize: 9, weight: .semibold), .foregroundColor: color, .kern: 1.1,
      ])
  }
  private let font = NSFont.systemFont(ofSize: 13.5)
  private func write(_ text: String, alpha: CGFloat = 1, caret: Bool = false) {
    currentTranscriptText = text
    let style = NSMutableParagraphStyle()
    style.lineBreakMode = caret ? .byTruncatingHead : .byTruncatingTail
    let body = NSMutableAttributedString(
      string: caret ? text + " ▏" : text,
      attributes: [
        .font: font, .paragraphStyle: style,
        .foregroundColor: Palette.white.withAlphaComponent(alpha),
      ])
    if caret {
      body.addAttribute(
        .foregroundColor, value: Palette.accentLight,
        range: NSRange(location: body.length - 2, length: 2))
    }
    transcript.attributedStringValue = body
  }
  private func fade() {
    guard !reduced else { return }
    let fade = CATransition()
    fade.type = .fade
    fade.duration = 0.16
    fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
    header.layer?.add(fade, forKey: "textFade")
    transcript.layer?.add(fade, forKey: "textFade")
  }

  private func needed(_ text: String) -> CGFloat {
    min(
      HUDMetrics.maxPillWidth,
      max(Self.minWidth, (text as NSString).size(withAttributes: [.font: font]).width + 64))
  }
  private func resize(_ width: CGFloat) {
    guard abs(width - widthSpring.target) > 8 || width == Self.minWidth else { return }
    widthSpring.target = width
    guard reduced else { return schedule() }
    widthSpring.snap()
    applyFrame()
  }

  func updateLiveText(_ text: String) {
    guard shownTarget, state.recording || state == .processing else { return }
    if privacyMode { return write("Speaking…", alpha: 0.85, caret: true) }
    if state == .locked && CACurrentMediaTime() < hintUntil {
      deferred = text
      return
    }
    let clean = Self.clean(String(text.suffix(512)))
    guard text.isEmpty || !clean.isEmpty else { return }
    let empty = text.isEmpty && state == .processing
    write(empty ? "Finishing…" : clean, alpha: empty ? 0.7 : 1, caret: !empty)
    if text.isEmpty || widthSpring.target < HUDMetrics.maxPillWidth { resize(needed(clean)) }
  }
  private static func clean(_ text: String) -> String {
    text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
  }

  private func show(
    _ next: HUDState, _ title: String, _ text: String, alpha: CGFloat = 1,
    word: String? = nil, announce: String? = nil, linger: TimeInterval? = nil
  ) {
    hideWorkItem?.cancel()
    let opening = !shownTarget
    if state == .success { renderer.stopMotion() }
    if opening || next == .listening {
      presence.stiffness = 420
      presence.dampingRatio = ["bloom": 0.8, "morph": 0.75, "unfurl": 0.55][revealStyle] ?? 1
      widthSpring.target = Self.minWidth
      if presence.value < 0.05 { widthSpring.snap() }
      presence.target = 1
      hostPanel.orderFrontRegardless()
    } else {
      fade()
    }
    state = next
    if next != .locked { deferredProcessingStatus = nil }
    deferred = nil
    if next != .listening { lockAfter = nil }
    lockPulse = SpringChannel(value: next == .locked ? 1 : 0, stiffness: 90)
    privateWord = word ?? title
    let copy = privacyMode ? privateWord : text
    setHeader(title, color: next.color)
    write(copy, alpha: alpha)
    if next == .locked { widthSpring.target = max(widthSpring.target, needed(copy)) }
    if next == .error { widthSpring.target = needed(copy) }
    refresh()
    if opening && reduced { reducedFade() }
    if next == .success && !reduced { renderer.celebrate(pillWrapper.frame) }
    if let announce, !announce.isEmpty, NSWorkspace.shared.isVoiceOverEnabled {
      NSAccessibility.post(
        element: NSApp as Any, notification: .announcementRequested,
        userInfo: [.announcement: announce, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }
    if let linger {
      let work = DispatchWorkItem { [weak self] in self?.hide() }
      hideWorkItem = work
      DispatchQueue.main.asyncAfter(deadline: .now() + linger, execute: work)
    }
  }

  func showListening(lockAfter: TimeInterval? = nil) {
    self.lockAfter = lockAfter
    listenStart = CACurrentMediaTime()
    renderer.audio = 0
    show(.listening, "Listening", placeholder, alpha: 0.45, announce: "Listening")
  }
  func showLocked() {
    guard shownTarget else { return }
    hintUntil = reduced ? 0 : CACurrentMediaTime() + 1.8
    show(.locked, "Locked", hint, alpha: 0.7, word: "Listening", announce: "Recording locked")
  }
  func showStarting() { show(.starting, "Microphone", "Getting ready…", word: "Finishing…") }
  func showBusy() { setHeader("Finishing previous dictation", color: Palette.accentLight) }
  func showProcessing() {
    let old = deferred.map(Self.clean) ?? currentTranscriptText
    let keep = shownTarget && !["", placeholder, hint].contains(old)
    let pendingStatus = deferredProcessingStatus
    show(
      .processing, pendingStatus ?? "Finishing", keep ? old : "Finishing…", alpha: 0.7,
      word: "Finishing…")
  }
  func updateProcessingStatus(_ text: String) {
    if state.recording {
      deferredProcessingStatus = text
      return
    }
    guard state == .processing else { return }
    deferredProcessingStatus = nil
    fade()
    setHeader(text, color: Palette.accentLight)
  }
  func showSuccess(text: String) {
    let clean = Self.clean(text)
    show(.success, "Done", clean.isEmpty ? "Done" : clean, announce: "Pasted", linger: 0.85)
  }
  func showCancelled() {
    show(.cancelled, "Cancelled", "Cancelled", alpha: 0.85, announce: "Cancelled", linger: 1)
  }
  func showError(message: String) {
    show(
      .error, "Error", message, alpha: 0.85, word: Self.shortErrorWord(message), announce: message,
      linger: Self.errorLinger(for: message))
  }
  static func errorLinger(for message: String) -> TimeInterval {
    message.count > 40 || message.hasPrefix("Copied") ? 3 : 1.4
  }
  static func shortErrorWord(_ message: String) -> String {
    let word = message.split(whereSeparator: \.isWhitespace).first
    let first = word?.trimmingCharacters(in: .alphanumerics.inverted) ?? ""
    return ["Copied", "Cancelled"].contains(first) ? first : "Error"
  }
  private func reducedFade() {
    hostView.alphaValue = shownTarget ? 0 : 1
    NSAnimationContext.runAnimationGroup { context in
      context.duration = 0.16
      hostView.animator().alphaValue = shownTarget ? 1 : 0
    } completionHandler: { [weak self] in
      MainActor.assumeIsolated { self?.schedule() }
    }
  }
  func hide() {
    deferredProcessingStatus = nil
    hideWorkItem?.cancel()
    renderer.stopMotion()
    indicators.icon.removeAllAnimations()
    lockAfter = nil
    deferred = nil
    lockPulse.snap()
    CATransaction.immediate { ring.update(progress: 0) }
    presence.stiffness = 700
    presence.dampingRatio = 1
    presence.target = 0
    guard reduced && hostPanel.isVisible else { return schedule() }
    presence.snap()
    geometry = nil
    reducedFade()
  }
}
