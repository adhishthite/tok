// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AppKit
import TokEngine

@MainActor public final class HUDController {
  let hud = FloatingHUD()
  private var enabled = true
  private var generation: UInt64 = 0
  public init(configuration: EngineConfiguration) {
    DispatchQueue.global(qos: .utility).async { [weak hud] in
      let pipeline = HUDRenderer.prewarm()
      DispatchQueue.main.async { [weak hud] in hud?.installPipeline(pipeline) }
    }
    update(configuration: configuration)
  }
  public func update(configuration: EngineConfiguration) {
    enabled = configuration.showHUD
    hud.privacyMode = configuration.privacyMode
    hud.hotkeyMode = configuration.hotkeyMode
    hud.shortcutLabel = configuration.shortcutLabel
    hud.revealStyle = configuration.hudRevealStyle
    hud.particlesEnabled = configuration.hudParticles
    if !enabled { hide() }
  }

  public func handle(_ event: EngineEvent) {
    guard enabled else { return }
    switch event {
    case .starting:
      generation &+= 1
      hud.showStarting()
    case .listening(let lockAfter):
      generation &+= 1
      hud.showListening(lockAfter: lockAfter)
    case .locked: hud.showLocked()
    case .processing: hud.showProcessing()
    case .busy: hud.showBusy()
    case .hidden: hide()
    case .failure(let message): hud.showError(message: message)
    case .success(let text): hud.showSuccess(text: text)
    case .cancelled: hud.showCancelled()
    case .liveText(let text): hud.updateLiveText(text)
    case .processingStatus(let text): showProcessingStatus(text)
    case .audioLevel(let db): hud.updateAudioLevel(db: db)
    case .captureStarted(let pid, let followFocus):
      guard followFocus else { return }
      let expected = generation
      FocusScreenResolver.resolve(frontmostPID: pid) { [weak self] screen in
        guard let self, self.generation == expected, let screen else { return }
        self.hud.retarget(to: screen)
      }
    default: break
    }
  }
  public func showProcessingStatus(_ text: String) {
    guard enabled else { return }
    hud.updateProcessingStatus(text)
  }

  public func preview() {
    generation &+= 1
    let expected = generation
    let sample = "Your words, right where you need them."
    hud.showListening()
    func after(_ delay: Double, _ action: @escaping @MainActor (FloatingHUD) -> Void) {
      DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
        guard let self, self.generation == expected else { return }
        action(self.hud)
      }
    }
    for i in 0..<24 {
      after(Double(i) * 0.08) { $0.updateAudioLevel(db: -32 + 12 * sin(Double(i) * 0.8)) }
    }
    after(0.6) { $0.updateLiveText(sample) }
    after(2) { $0.showSuccess(text: sample) }
  }
  public func hide() {
    generation &+= 1
    hud.hide()
  }
}
