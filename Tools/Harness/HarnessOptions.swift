// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Command-line options. Defaults run three arms, 60 turns each, in interleaved blocks.
struct HarnessOptions {
  var arms = ["baseline", "warm90", "aligned"]
  var turnsPerArm = 60
  var blockSize = 6
  var seed: UInt64 = 38
  var maxMinutes = 360.0
  /// Multiplies every sampled idle gap (never below 1 s). Below 1 it shifts warm90 turns
  /// out of the cold regime, so use it only for arms that keep the microphone warm-off,
  /// where every turn is cold whatever the gap.
  var gapScale = 1.0
  /// How far below TRAIL_SILENCE_DB the room must sit before a block starts. The adaptive
  /// quiet line (QUIET_MARGIN_DB) lifts the capture's quiet line above steady room tone, so
  /// 0 admits a normal room. Use 5 with the fixedquiet arm, which has no adaptive line.
  var ambientMarginDb = 0.0
  /// Skips the quiet-room gate. Results then include noise-driven tail caps.
  var allowNoisy = false
  /// Stream clips straight into the Live client, many at once, instead of playing them.
  var direct = false
  /// Send clips to the REST client alone, with no Live socket.
  var rest = false
  /// Run the vocabulary analyzer on `historyDB`.
  var analyze = false
  var historyDB = ""
  /// Analyze mode: the local stage only, with nothing sent and no API key needed.
  var offline = false
  /// Two arms at two workers hold four sockets, inside the Free tier's session limit.
  var workers = 2
  /// How many times a background mode runs each clip, or the analyzer, on each arm.
  var repeats = 1
  /// Direct and REST modes: quiet after the last word. The default is the capture engine's own
  /// tail after a release on the last word, about 60 to 90 ms (capture_finalize_ms in
  /// history.db). A longer tail is a speaker who pauses before letting go, which is when hybrid
  /// speech detection can finalize early.
  var tailMs = 80.0
  /// Replaces GEMINI_LIVE_MODEL for every arm. Empty keeps this Mac's setting.
  var liveModel = ""
  /// Phrase-id prefixes to keep, for example ["p"] for the paragraph clips. Empty keeps all.
  var only: [String] = []
  private(set) var armsGiven = false
  var root = URL(
    fileURLWithPath: ProcessInfo.processInfo.environment["TOK_PROJECT_ROOT"]
      ?? FileManager.default.currentDirectoryPath)

  /// Live sessions a Free tier key may hold open at once.
  static let freeTierSessions = 5

  /// Set when direct mode would hold more sockets than a Free tier key allows.
  var sessionWarning: String? {
    let sockets = workers * arms.count
    guard direct, sockets > Self.freeTierSessions else { return nil }
    return
      "Warning: \(workers) workers x \(arms.count) arms hold \(sockets) Live sessions, above the "
      + "Free tier limit of \(Self.freeTierSessions). Expect refused connections without a paid key."
  }

  static let usage = """
    Usage: TokHarness [--arms a,b,c] [--turns-per-arm N] [--block N] [--seed N]
                      [--max-minutes M] [--gap-scale X] [--ambient-margin-db D] [--allow-noisy]
                      [--only p1,p2] [--smoke]
           TokHarness --direct [--arms a,b] [--workers N] [--repeats N] [--seed N]
                      [--live-model ID] [--tail-ms MS]
           TokHarness --rest [--arms a,b] [--workers N] [--repeats N] [--seed N]
                      [--tail-ms MS]
           TokHarness --analyze --history-db FILE [--offline] [--arms a,b] [--repeats N]
    Arms: \(HarnessArm.catalog.map(\.name).joined(separator: ", "))
    --smoke   two turns per arm with short gaps, to check the setup end to end.
    --direct  every clip on every arm, streamed to the Live client in parallel. Measures
              the end signal, round trip, and accuracy; not capture start or the tail.
              Default arms: baseline, aligned. Each worker holds one socket per arm; the
              default of 2 workers keeps two arms inside the Free tier's 5 sessions.
    --rest    every clip on every arm through the REST client alone. Measures latency,
              tokens, and accuracy. Default arms: baseline, rest-transcribe-1.
    --analyze the vocabulary analyzer on a fixture history. Measures latency, schema
              validity, suggestion counts, and tokens. Default arms: baseline,
              analyze-helium. --offline sends nothing.
    --live-model  the Live model for every arm, for example gemini-transcribe-live-1.
    --tail-ms  quiet after the last word in --direct and --rest, 80 by default. Use 1000 or
              more with hybrid-vad, which gains only when the speaker pauses before release.
    A default arm that already is this Mac's setting becomes its alternate: aligned and
    legacy, the two REST arms, the two analyzer arms. Any other arm whose settings match
    baseline on this Mac is skipped.
    """

  static func parse(_ arguments: [String]) throws -> HarnessOptions {
    var options = HarnessOptions()
    var iterator = arguments.makeIterator()
    func value(_ flag: String) throws -> String {
      guard let next = iterator.next() else { throw HarnessError.usage("\(flag) needs a value") }
      return next
    }
    while let argument = iterator.next() {
      switch argument {
      case "--arms":
        options.arms = try value(argument).split(separator: ",").map(String.init)
        options.armsGiven = true
      case "--turns-per-arm":
        options.turnsPerArm = try Self.positive(value(argument), argument)
      case "--block":
        options.blockSize = try Self.positive(value(argument), argument)
      case "--seed":
        guard let seed = UInt64(try value(argument)) else {
          throw HarnessError.usage("--seed needs an integer")
        }
        options.seed = seed
      case "--max-minutes":
        guard let minutes = Double(try value(argument)), minutes > 0 else {
          throw HarnessError.usage("--max-minutes needs a positive number")
        }
        options.maxMinutes = minutes
      case "--gap-scale":
        guard let scale = Double(try value(argument)), scale > 0 else {
          throw HarnessError.usage("--gap-scale needs a positive number")
        }
        options.gapScale = scale
      case "--ambient-margin-db":
        guard let margin = Double(try value(argument)), margin >= 0 else {
          throw HarnessError.usage("--ambient-margin-db needs a number of 0 or more")
        }
        options.ambientMarginDb = margin
      case "--direct":
        options.direct = true
      case "--rest":
        options.rest = true
      case "--analyze":
        options.analyze = true
      case "--history-db":
        options.historyDB = NSString(string: try value(argument)).expandingTildeInPath
      case "--offline":
        options.offline = true
      case "--tail-ms":
        guard let tail = Double(try value(argument)), tail >= 0, tail <= 10_000 else {
          throw HarnessError.usage("--tail-ms needs a number from 0 to 10000")
        }
        options.tailMs = tail
      case "--live-model":
        options.liveModel = try value(argument)
      case "--workers":
        options.workers = try Self.positive(value(argument), argument)
      case "--repeats":
        options.repeats = try Self.positive(value(argument), argument)
      case "--only":
        options.only = try value(argument).split(separator: ",").map(String.init)
      case "--allow-noisy":
        options.allowNoisy = true
      case "--smoke":
        options.turnsPerArm = 2
        options.blockSize = 2
        options.gapScale = 0.05
      case "-h", "--help":
        throw HarnessError.usage(nil)
      default:
        throw HarnessError.usage("unknown argument \(argument)")
      }
    }
    guard [options.direct, options.rest, options.analyze].count(where: { $0 }) <= 1 else {
      throw HarnessError.usage("choose one of --direct, --rest, and --analyze")
    }
    if options.analyze, options.historyDB.isEmpty {
      throw HarnessError.usage("--analyze needs --history-db with a fixture history")
    }
    if !options.analyze, options.offline || !options.historyDB.isEmpty {
      throw HarnessError.usage("--history-db and --offline belong to --analyze")
    }
    if !options.armsGiven {
      // Warm-microphone arms mean nothing without a microphone.
      if options.direct { options.arms = ["baseline", "aligned"] }
      if options.rest { options.arms = ["baseline", "rest-transcribe-1"] }
      if options.analyze { options.arms = ["baseline", "analyze-helium"] }
    }
    try validateArms(options.arms)
    for arm in options.arms where HarnessArm.named(arm) == nil {
      throw HarnessError.usage("unknown arm \(arm)")
    }
    return options
  }

  static func validateArms(_ arms: [String]) throws {
    guard !arms.isEmpty else { throw HarnessError.usage("choose at least one distinct arm") }
    guard Set(arms).count == arms.count else { throw HarnessError.usage("duplicate arm name") }
  }

  private static func positive(_ text: String, _ flag: String) throws -> Int {
    guard let number = Int(text), number > 0 else {
      throw HarnessError.usage("\(flag) needs a positive integer")
    }
    return number
  }
}
