// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AVFoundation
import Foundation

/// Players are owned by the serial queue and loaded on the first request for each sound.
final class SoundManager: @unchecked Sendable {
  private static let shared = SoundManager()
  private let queue: DispatchQueue
  private let load: @Sendable (String) -> AVAudioPlayer?
  private var players: [String: AVAudioPlayer] = [:]

  init(
    queue: DispatchQueue = DispatchQueue(label: "com.adhishthite.tok.sounds", qos: .userInitiated),
    load: @escaping @Sendable (String) -> AVAudioPlayer? = { SoundManager.loadPlayer($0) }
  ) {
    self.queue = queue
    self.load = load
  }

  // Engine startup still calls this. Individual play requests load their own player.
  static func prepare() {}

  static func playStartSound() { shared.play("ready", volume: 0.35) }
  static func playReleaseSound(volumeScale: Float = 1) {
    shared.play("end", volume: min(0.6, 0.25 * volumeScale))
  }
  static func playLockSound(volumeScale: Float = 1) {
    shared.play("lock", volume: min(0.7, 0.35 * volumeScale))
  }
  static func playCommitSound() { shared.play("complete", volume: 0.25) }
  static func playErrorSound() { shared.play("error", volume: 0.4) }

  func play(_ name: String, volume: Float) {
    queue.async {
      guard let player = self.players[name] ?? self.load(name) else { return }
      self.players[name] = player
      player.stop()
      player.currentTime = 0
      player.volume = volume
      player.play()
    }
  }

  private static func loadPlayer(_ name: String) -> AVAudioPlayer? {
    let url =
      Bundle.main.url(forResource: name, withExtension: "wav", subdirectory: "Sounds")
      ?? Bundle.main.url(forResource: name, withExtension: "wav")
    guard let url else { return nil }
    return try? AVAudioPlayer(contentsOf: url)
  }
}
