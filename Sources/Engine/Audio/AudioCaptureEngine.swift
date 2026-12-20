// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AVFoundation
import AppKit
import AudioToolbox
import Carbon
import CoreAudio
import Foundation
import IOKit
import Network
import SQLite3

final class AudioCaptureEngine {
  let audioEngine = AVAudioEngine()
  private var audioConverter: AVAudioConverter?
  private let targetFormat: AVAudioFormat

  // Dedicated background audio processing queue (keeps CoreAudio render thread non-blocking)
  let audioProcessingQueue = DispatchQueue(
    label: "com.adhishthite.tok.audioProcessing", qos: .userInteractive)

  // A condition, so the trailing-capture wait sleeps until new audio lands in the state this
  // lock guards instead of polling it. Everyone else uses it as a plain lock.
  let lock = NSCondition()
  var isRecording: Bool = false
  var isEngineRunning: Bool { lifecycle.healthy }
  private var tapInstalled = false
  private var notificationObservers: [NSObjectProtocol] = []
  private var bufferEpoch: UInt64 = 0
  var turnInterrupted = false
  private var interruptionNotified = false
  private var queuedBuffers = 0
  // Buffer health goes straight to the lifecycle's own queue. It used to hop through main,
  // so a main-thread stall of about a second aged every buffer past the recovery
  // controller's 0.75 s freshness window: a live hold was interrupted with "Microphone
  // stopped delivering audio" and the hardware was rebuilt while audio was still flowing.
  // Internal, not private, so a test can assert the delivery target stays off main.
  lazy var healthDelivery = QueueDelivery<(UInt64, TimeInterval)>(queue: lifecycle.queue) {
    [weak self] value in
    self?.lifecycle.receivedBufferOnQueue(generation: value.0, at: value.1)
  }
  private lazy var overloadDelivery = MainQueueDelivery<UInt64> { [weak self] epoch in
    guard let self else { return }
    self.lock.lock()
    let current = self.bufferEpoch == epoch && self.turnInterrupted
    self.lock.unlock()
    if current { self.interruptCapture("Microphone audio processing could not keep up") }
  }
  var onCaptureInterrupted: ((String) -> Void)?
  lazy var lifecycle = MicrophoneLifecycle(
    rebuild: { [weak self] in self?.rebuildHardware() ?? false },
    stop: { [weak self] in self?.stopHardware() },
    running: { [weak self] in self?.audioEngine.isRunning ?? false },
    interrupted: { [weak self] reason in self?.interruptCapture(reason) }
  )
  var recordedPCMData = Data()
  private var chunkCount: Int = 0
  var recordingStartTime: CFAbsoluteTime = 0
  private var lastMeterUpdateTime: CFAbsoluteTime = 0
  // Latest RMS level while recording, read by stopRecording's adaptive trailing-capture
  // wait; updated and signaled on every buffer, not just at the 10Hz meter throttle.
  private var lastLevelDb: Double = -120.0
  private var lastLevelTime: CFAbsoluteTime = 0
  // Under `lock`. Nobody wants the rest of this turn's trailing capture, so its wait must end.
  private var trailingCaptureCancelled = false

  // Pre-roll ring (default 400ms = 6400 samples @ 16kHz = 12800 bytes). Under `lock`.
  var preRollRing: PreRollRing
  private var preRollBytesInTurn = 0
  // Count of analyzer frames contributed by pre-roll audio at the start of this turn
  // (onset_db excludes them). Set once, right after the pre-roll folds into the
  // stats accumulator in startRecordingOnQueue, under `lock` like preRollBytesInTurn.
  private var preRollFrameCountInTurn = 0

  // Streaming chunk accumulator (CHUNK_MS; default 100ms = 3200 bytes, the size the
  // dedicated transcribe model's docs suggest)
  private var pendingChunkBuffer = Data()
  // Under `lock`, like silenceFlushBytes: a live settings change replaces both between turns.
  private var streamingChunkTargetBytes: Int

  // Synthetic trailing silence appended at stopRecording (SILENCE_FLUSH_MS; 0 disables)
  private var silenceFlushBytes: Int

  // Silence-gate statistics, accumulated inline as audio arrives so stopRecording never
  // rescans the whole clip on the key-up critical path. Framing is continuous across
  // chunks AND across the pre-roll/live boundary, matching a whole-clip scan exactly. Under
  // `lock`; per-frame dB values are classified against the caller's threshold at
  // stopRecording time (the threshold is a stopRecording argument).
  var analyzer = PCMAnalyzer()

  /// The most recording storage an idle engine may keep. A longer turn gives its buffer back.
  static let maxRetainedRecordingBytes = 1_048_576

  // After this long without a buffer the last level says nothing about the room.
  private static let levelStaleSec = 0.30

  var onAudioChunk: ((Data) -> Void)?
  var onAudioLevel: ((Double) -> Void)?

  // Milliseconds of pre-roll audio actually prepended to the turn now finishing (0
  // when pre-roll was off or the mic was cold). Snapshot under `lock`, then compute outside
  // it - no I/O or callbacks here, just arithmetic on the copy.
  var preRollMsUsedInTurn: Double {
    lock.lock()
    let bytes = preRollBytesInTurn
    lock.unlock()
    return Double(bytes) / 32.0
  }

  // First-word-clipping proxy - the loudest of the first five 20ms frames of
  // NEWLY captured audio after capture start, excluding pre-roll. NULL (nil) if the clip has
  // no post-pre-roll frames at all. Snapshot under `lock`, compute outside it.
  var onsetDbInTurn: Double? {
    lock.lock()
    let frames = analyzer.frameLevels
    let preRollFrames = preRollFrameCountInTurn
    lock.unlock()
    return Self.onsetDb(frames: frames, preRollFrameCount: preRollFrames)
  }

  /// Pure function backing `onsetDbInTurn`, tested directly: the max of up to the first five
  /// frames at and after `preRollFrameCount`, or nil if none exist.
  static func onsetDb(frames: [Double], preRollFrameCount: Int) -> Double? {
    let start = max(0, preRollFrameCount)
    guard start < frames.count else { return nil }
    let end = min(frames.count, start + 5)
    return frames[start..<end].max()
  }

  /// Speech keeps at least this much headroom above the adaptive quiet line.
  static let quietSpeechHeadroomDb = 12.0

  /// The level below which the trailing-capture wait counts audio as quiet. In a quiet room
  /// it is the configured threshold. In a room whose own level reaches that threshold, the
  /// fixed line would read room tone as speech and hold every turn to the cap, so the line
  /// rises to the turn's room floor (10th percentile of its 20 ms frames: pauses between
  /// words fall to room level) plus `marginDb`, but never closer than
  /// `quietSpeechHeadroomDb` to the turn's speech level (90th percentile), so words are never
  /// read as quiet. Too few frames to estimate either, or a zero margin, keeps the
  /// configured threshold. It governs only the wait after release; quiet banked before
  /// release is always judged against the configured threshold.
  static func quietThresholdDb(frames: [Double], configuredDb: Double, marginDb: Double)
    -> Double
  {
    quietThresholdDb(
      levels: SortedLevels(frames), configuredDb: configuredDb, marginDb: marginDb)
  }

  static func quietThresholdDb(levels: SortedLevels, configuredDb: Double, marginDb: Double)
    -> Double
  {
    guard marginDb > 0, levels.values.count >= 10 else { return configuredDb }
    let floor = levels.percentile(0.10)
    let speech = levels.percentile(0.90)
    return max(configuredDb, min(floor + marginDb, speech - quietSpeechHeadroomDb))
  }

  /// Pure function backing CaptureFinalizeStats.noiseFloorDb, tested directly. 10th
  /// percentile (linear interpolation between the two closest ranks) of every per-20ms-frame
  /// dB value in the clip. nil if fewer than 10 frames exist - too little signal for a
  /// percentile to mean anything.
  static func noiseFloorDb(frames: [Double]) -> Double? { noiseFloorDb(SortedLevels(frames)) }

  static func noiseFloorDb(_ levels: SortedLevels) -> Double? {
    levels.values.count >= 10 ? levels.percentile(0.10) : nil
  }

  /// Pure function classifying why the adaptive trailing-capture loop just broke
  /// (called only at the instant `postRollWakeDelay` returns <= 0 for the same arguments, so
  /// it mirrors that function's own branching rather than re-deciding anything). `quietIsStale`
  /// is whether the iteration that made quiet win was a stale level reading rather than a
  /// genuine below-threshold one; it only changes the result when quiet (not cap) wins.
  static func trailExitReason(
    now: TimeInterval, entryTime: TimeInterval, quietStart: TimeInterval?, graceSec: Double,
    minTrailSec: Double, maxTrailSec: Double, quietIsStale: Bool
  ) -> String {
    if entryTime + maxTrailSec - now <= 0 { return "cap" }
    if let quietStart = quietStart, quietStart + graceSec - now <= 0,
      entryTime + minTrailSec - now <= 0
    {
      return quietIsStale ? "quiet_stale" : "quiet"
    }
    // Unreachable when called only at a genuine break (see postRollWakeDelay: those are the
    // only two conditions under which it returns <= 0), kept as an honest default rather than
    // one that claims a quiet exit that was not actually satisfied.
    return "cap"
  }

  // Device metadata is written on the hardware queue and read through a locked snapshot.
  private var inputSnapshot: InputDeviceCatalog.Device?
  var currentInput: InputDeviceCatalog.Device? {
    lock.lock()
    defer { lock.unlock() }
    return inputSnapshot
  }
  private let preferredInputDevice: String
  private var autoInput: Bool { preferredInputDevice.lowercased() == "auto" }
  // Hardware-queue-only: a lid flip arrived mid-dictation; re-pin once the turn is over.
  private var pendingReselect = false

  init(
    preRollMs: Int = 400, chunkMs: Int = 100, silenceFlushMs: Int = 200, inputDevice: String = ""
  ) {
    self.preferredInputDevice = inputDevice
    // Standard 16kHz 16-bit Mono Linear PCM for speech AI models
    self.targetFormat = AVAudioFormat(
      commonFormat: .pcmFormatInt16,
      sampleRate: 16000.0,
      channels: 1,
      interleaved: true
    )!
    // 16,000 samples/sec * 2 bytes/sample = 32 bytes per ms
    self.preRollRing = PreRollRing(capacity: max(0, preRollMs * 16))
    self.streamingChunkTargetBytes = Self.chunkBytes(milliseconds: chunkMs)
    self.silenceFlushBytes = Self.silenceBytes(milliseconds: silenceFlushMs)
  }

  private static func chunkBytes(milliseconds: Int) -> Int { max(640, milliseconds * 32) }
  private static func silenceBytes(milliseconds: Int) -> Int { max(0, milliseconds * 32) }

  /// Replaces the streaming frame sizes without touching the hardware. Call it between turns.
  func applyStreaming(chunkMs: Int, silenceFlushMs: Int) {
    lock.lock()
    streamingChunkTargetBytes = Self.chunkBytes(milliseconds: chunkMs)
    silenceFlushBytes = Self.silenceBytes(milliseconds: silenceFlushMs)
    lock.unlock()
  }

  func setup(startImmediately: Bool = true) -> Bool {
    // Initialize lazy delivery/state objects before hardware work can access them.
    _ = lifecycle
    _ = healthDelivery
    _ = overloadDelivery
    // Device changes (AirPods connect/disconnect, default-input switch) invalidate both
    // the tap's captured format and the converter; AVAudioEngine posts this after
    // reconfiguring itself. Forward notifications to the serialized hardware lifecycle.
    notificationObservers.append(
      NotificationCenter.default.addObserver(
        forName: .AVAudioEngineConfigurationChange, object: audioEngine, queue: .main
      ) { [weak self] _ in
        self?.handleConfigurationChange()
      })
    // A lid open/close with an external display attached always reshuffles the screen
    // list; that's the trigger for INPUT_DEVICE=auto (the HAL itself often stays quiet).
    if autoInput {
      notificationObservers.append(
        NotificationCenter.default.addObserver(
          forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
          self?.reselectForLidState()
        })
    }

    if startImmediately { lifecycle.start() }
    return true
  }

  deinit {
    for observer in notificationObservers { NotificationCenter.default.removeObserver(observer) }
  }

  // Bound copied hardware buffers before allocation; callbacks never perform conversion.
  private func installTap(on inputNode: AVAudioInputNode, format: AVAudioFormat) {
    let epoch = bufferEpoch
    let generation = lifecycle.generation
    let healthDelivery = self.healthDelivery
    let overloadDelivery = self.overloadDelivery
    inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] (buffer, when) in
      guard let self = self else { return }
      self.lock.lock()
      let currentEpoch = self.bufferEpoch == epoch
      let accepted = currentEpoch && self.queuedBuffers < 8
      if accepted {
        self.queuedBuffers += 1
      } else if currentEpoch && self.isRecording {
        self.turnInterrupted = true
      }
      self.lock.unlock()
      guard accepted else {
        if currentEpoch { overloadDelivery.submit(epoch) }
        return
      }
      var enqueued = false
      defer {
        if !enqueued {
          self.lock.lock()
          self.queuedBuffers -= 1
          if self.isRecording { self.turnInterrupted = true }
          self.lock.unlock()
          overloadDelivery.submit(epoch)
        }
      }
      guard
        let bufferCopy = AVAudioPCMBuffer(
          pcmFormat: buffer.format, frameCapacity: buffer.frameCapacity)
      else { return }
      bufferCopy.frameLength = buffer.frameLength
      let source = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
      let destination = UnsafeMutableAudioBufferListPointer(bufferCopy.mutableAudioBufferList)
      guard source.count == destination.count else { return }
      for index in source.indices {
        guard let src = source[index].mData, let dst = destination[index].mData,
          source[index].mDataByteSize <= destination[index].mDataByteSize
        else { return }
        memcpy(dst, src, Int(source[index].mDataByteSize))
      }
      let capturedAt = ProcessInfo.processInfo.systemUptime

      enqueued = true
      self.audioProcessingQueue.async {
        defer {
          self.lock.lock()
          self.queuedBuffers -= 1
          self.lock.unlock()
        }
        self.lock.lock()
        let current = self.bufferEpoch == epoch
        self.lock.unlock()
        guard current else { return }
        self.processIncomingBufferOnQueue(
          bufferCopy, generation: generation, capturedAt: capturedAt, healthDelivery: healthDelivery
        )
      }
    }
  }

  // A configuration notification can arrive before the replacement format is usable.
  // Recovery preserves run intent and retries the complete tap/converter setup.
  private func handleConfigurationChange() {
    lifecycle.configurationChanged()
  }

  // INPUT_DEVICE=auto. Inspect on the hardware queue; only change a different device.
  // Defer until the turn ends while recording, since rebuilding would drop buffers.
  func reselectForLidState() {
    lifecycle.queue.async { [self] in reselectOnHardwareQueue() }
  }

  private func reselectOnHardwareQueue() {
    guard autoInput else { return }
    let devices = InputDeviceCatalog.inputDevices()
    guard let target = targetInput(in: devices), let unit = audioEngine.inputNode.audioUnit,
      activeDevice(of: unit) != target.id
    else { return }

    lock.lock()
    let recording = isRecording
    lock.unlock()
    if recording {
      pendingReselect = true
      return
    }
    pendingReselect = false
    lifecycle.configurationChanged()
  }

  // Main-thread-only, called after each turn settles.
  func applyPendingReselect() {
    lifecycle.queue.async { [self] in
      if pendingReselect { reselectOnHardwareQueue() }
    }
  }

  private func interruptCapture(_ reason: String) {
    lock.lock()
    let notify = isRecording && !interruptionNotified
    if isRecording {
      turnInterrupted = true
      interruptionNotified = true
      lock.broadcast()
    }
    lock.unlock()
    if notify { onCaptureInterrupted?(reason) }
  }

  private func stopHardware() {
    audioEngine.stop()
    if tapInstalled {
      audioEngine.inputNode.removeTap(onBus: 0)
      tapInstalled = false
    }
    audioProcessingQueue.sync {
      lock.lock()
      bufferEpoch &+= 1
      preRollRing.removeAll()
      lock.unlock()
      audioConverter = nil
    }
  }

  private func rebuildHardware() -> Bool {
    let inputNode = audioEngine.inputNode
    applyInputDeviceSelection()
    let inputFormat = inputNode.outputFormat(forBus: 0)
    guard inputFormat.sampleRate.isFinite, inputFormat.sampleRate > 0,
      inputFormat.channelCount > 0,
      let converter = AVAudioConverter(from: inputFormat, to: targetFormat)
    else {
      Log.warn("MIC", "Microphone format unavailable; recovery will retry.")
      return false
    }
    audioProcessingQueue.sync { self.audioConverter = converter }
    installTap(on: inputNode, format: inputFormat)
    tapInstalled = true
    audioEngine.prepare()
    do {
      try audioEngine.start()
      return true
    } catch {
      Log.warn("MIC", "Microphone start failed; recovery will retry.")
      return false
    }
  }

  private func targetInput(in devices: [InputDeviceCatalog.Device]) -> InputDeviceCatalog.Device? {
    if autoInput {
      return InputDeviceCatalog.autoSelection(
        in: devices, lidClosed: InputDeviceCatalog.lidClosed() ?? false)
    }
    return InputDeviceCatalog.match(preferredInputDevice, in: devices)
  }

  var currentInputLabel: String {
    guard let d = currentInput else { return "unknown input" }
    return d.label + (d.isDefault ? " (system default)" : "")
  }

  // Pins the AUHAL behind inputNode to the configured device (the property must be set
  // before the engine initializes the unit, which prepare()/start() does), then records
  // whichever device the unit ended up on - pinned, or the default when nothing matched.
  private func applyInputDeviceSelection() {
    let devices = InputDeviceCatalog.inputDevices()
    let unit = audioEngine.inputNode.audioUnit

    if !preferredInputDevice.isEmpty {
      if let match = targetInput(in: devices) {
        // Skip the write when already on the device: on a configuration change the
        // unit is initialized and the property write would fail, but the pin holds.
        if let unit = unit, activeDevice(of: unit) != match.id {
          var deviceID = match.id
          let status = AudioUnitSetProperty(
            unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
            &deviceID, UInt32(MemoryLayout<AudioDeviceID>.size))
          if status != noErr {
            Log.warn(
              "MIC",
              "Could not pin input to \(match.label) (OSStatus \(status)) - using whatever the engine has."
            )
          }
        }
      } else if !autoInput {
        let available = devices.map { $0.name }.joined(separator: ", ")
        Log.warn(
          "MIC",
          "INPUT_DEVICE \"\(preferredInputDevice)\" matched no input device - using the system default. Available: \(available)"
        )
      }
    }

    let selectedInput: InputDeviceCatalog.Device?
    if let unit = unit, let activeID = activeDevice(of: unit) {
      selectedInput =
        devices.first(where: { $0.id == activeID })
        ?? InputDeviceCatalog.describe(
          activeID, isDefault: activeID == InputDeviceCatalog.defaultInputDevice())
    } else {
      selectedInput = devices.first(where: { $0.isDefault })
    }
    lock.lock()
    inputSnapshot = selectedInput
    lock.unlock()
  }

  private func activeDevice(of unit: AudioUnit) -> AudioDeviceID? {
    var activeID = AudioDeviceID(0)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    let status = AudioUnitGetProperty(
      unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &activeID, &size)
    guard status == noErr, activeID != 0 else { return nil }
    return activeID
  }

  func suspendEngine(completion: @escaping () -> Void = {}) {
    lock.lock()
    let recording = isRecording
    lock.unlock()
    guard !recording else { return }
    lifecycle.suspend(completion: completion)
  }

  func ensureReady(completion: @escaping (Bool) -> Void) {
    lifecycle.ensureReady(completion)
  }

  func prepareInput(completion: @escaping (MicrophonePreparationMeasurement) -> Void) {
    lifecycle.queue.async { [self] in
      let start = ProcessInfo.processInfo.systemUptime
      let node = audioEngine.inputNode
      var running: UInt32 = 0
      var size = UInt32(MemoryLayout<UInt32>.size)
      let status =
        node.audioUnit.map {
          AudioUnitGetProperty(
            $0, kAudioOutputUnitProperty_IsRunning, kAudioUnitScope_Global, 0, &running, &size)
        } ?? kAudio_ParamError
      let measurement = MicrophonePreparationMeasurement(
        milliseconds: (ProcessInfo.processInfo.systemUptime - start) * 1000,
        engineRunning: audioEngine.isRunning, audioUnitStatus: status, audioUnitRunning: running)
      DispatchQueue.main.async { completion(measurement) }
    }
  }

  func cancelPendingReadiness() { lifecycle.cancelPendingReadiness() }

  private func processIncomingBufferOnQueue(
    _ inputBuffer: AVAudioPCMBuffer, generation: UInt64, capturedAt: TimeInterval,
    healthDelivery: QueueDelivery<(UInt64, TimeInterval)>
  ) {
    guard let converter = audioConverter, inputBuffer.format == converter.inputFormat,
      inputBuffer.format.sampleRate.isFinite, inputBuffer.format.sampleRate > 0
    else {
      discardFailedBuffer()
      return
    }

    let ratio = 16000.0 / inputBuffer.format.sampleRate
    let outCapacity = AVAudioFrameCount(Double(inputBuffer.frameLength) * ratio + 64)
    guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity)
    else {
      discardFailedBuffer()
      return
    }

    var error: NSError?
    var consumed = false

    let status = converter.convert(to: outputBuffer, error: &error) { _, outStatus in
      if !consumed {
        consumed = true
        outStatus.pointee = .haveData
        return inputBuffer
      } else {
        outStatus.pointee = .noDataNow
        return nil
      }
    }

    guard status != .error, error == nil else {
      discardFailedBuffer()
      return
    }
    if outputBuffer.frameLength > 0, let int16Pointer = outputBuffer.int16ChannelData?[0] {
      healthDelivery.submit((generation, capturedAt))
      // int16Pointer points into outputBuffer, a local alive for this call.
      receive(UnsafeBufferPointer(start: int16Pointer, count: Int(outputBuffer.frameLength)))
    }
  }

  /// audioProcessingQueue-only. Takes in one converted buffer: into the pre-roll while idle, or
  /// into the recording, its statistics, and the streaming frames while a key is held.
  func receive(_ samples: UnsafeBufferPointer<Int16>) {
    lock.lock()
    if turnInterrupted && isRecording {
      lock.unlock()
      return
    }
    guard isRecording else {
      preRollRing.append(samples)
      lock.unlock()
      return
    }

    let bytes = UnsafeRawBufferPointer(samples)
    recordedPCMData.append(contentsOf: bytes)
    pendingChunkBuffer.append(contentsOf: bytes)
    chunkCount += 1
    // One pass yields the clip statistics and this buffer's level, so the trailing-capture
    // wait sees the level at the instant the samples are part of the recording.
    let db = analyzer.append(samples)
    let now = ProcessInfo.processInfo.systemUptime
    lastLevelDb = db
    lastLevelTime = now
    lock.broadcast()

    // 10Hz meter throttle decision must happen under the lock since it mutates
    // lastMeterUpdateTime; only snapshot the meter's inputs when actually needed.
    var shouldUpdateMeter = false
    var elapsed: Double = 0
    var kbStreamed: Double = 0
    var chunkCountSnapshot = 0
    if (now - lastMeterUpdateTime) > 0.10 {
      lastMeterUpdateTime = now
      shouldUpdateMeter = true
      elapsed = now - recordingStartTime
      kbStreamed = Double(recordedPCMData.count) / 1024.0
      chunkCountSnapshot = chunkCount
    }

    // Coalesce audio into CHUNK_MS frames (default 100 ms) before dispatching to WebSocket
    var toStream: Data? = nil
    if pendingChunkBuffer.count >= streamingChunkTargetBytes {
      toStream = pendingChunkBuffer
      pendingChunkBuffer.removeAll(keepingCapacity: true)
    }
    lock.unlock()

    // Audio delivery leads everything else on this queue: stdout is unbuffered and the
    // meter write below is a synchronous flush, so a slow or blocked terminal must
    // never sit between a finished chunk and its trip to the WebSocket.
    if let toStream { streamCapturedAudio(toStream) }

    // HUD level first, terminal meter last - the print is the only call here that can
    // block on an external consumer.
    if shouldUpdateMeter {
      onAudioLevel?(db)
      let meterBars = renderVolumeMeter(db: db)
      Log.meter(
        "🎙️  RECORDING [\(meterBars)] \(String(format: "%5.1f", db)) dB | \(String(format: "%.2fs", elapsed)) | \(String(format: "%.1f", kbStreamed)) KB streamed (#\(chunkCountSnapshot))"
      )
    }
  }

  func streamCapturedAudio(_ pcm: Data) {
    // Discard zero-only frames from Live while retaining the recorded samples and health.
    guard pcm.contains(where: { $0 != 0 }) else { return }
    onAudioChunk?(pcm)
  }

  // A single conversion failure loses speech even when the following buffer is healthy.
  func discardFailedBuffer() {
    lock.lock()
    if isRecording {
      turnInterrupted = true
      lock.broadcast()
    }
    let epoch = bufferEpoch
    lock.unlock()
    overloadDelivery.submit(epoch)
  }

  private func renderVolumeMeter(db: Double) -> String {
    let normalized = max(0.0, min(1.0, (db + 50.0) / 50.0))
    let totalBlocks = 12
    let filledBlocks = Int(round(normalized * Double(totalBlocks)))
    let emptyBlocks = totalBlocks - filledBlocks

    let filledStr = String(repeating: "█", count: filledBlocks)
    let emptyStr = String(repeating: "░", count: emptyBlocks)
    return "\(filledStr)\(emptyStr)"
  }

  /// Empties a recording for reuse. Storage above `maxRetainedRecordingBytes` is freed instead
  /// of kept, so one long dictation does not set the engine's idle footprint. Returns whether
  /// the storage was freed.
  @discardableResult
  static func recycleRecording(_ recording: inout Data) -> Bool {
    guard recording.count <= maxRetainedRecordingBytes else {
      recording = Data()
      return true
    }
    recording.removeAll(keepingCapacity: true)
    return false
  }

  @discardableResult func startRecording() -> Bool {
    guard isEngineRunning else { return false }
    audioProcessingQueue.sync { startRecordingOnQueue() }
    return true
  }

  /// audioProcessingQueue-only.
  func startRecordingOnQueue() {
    lock.lock()
    turnInterrupted = false
    interruptionNotified = false
    trailingCaptureCancelled = false
    Self.recycleRecording(&recordedPCMData)
    pendingChunkBuffer.removeAll(keepingCapacity: true)
    analyzer.reset()

    // Prepend rolling pre-roll buffer to prevent clipped first syllable
    preRollBytesInTurn = 0
    preRollFrameCountInTurn = 0
    var immediatePreRollChunk: Data? = nil
    let preRoll = preRollRing.samples
    if !preRoll.isEmpty {
      let chunk = preRoll.withUnsafeBytes { Data($0) }
      preRollBytesInTurn = chunk.count
      recordedPCMData.append(chunk)
      immediatePreRollChunk = chunk
      // Pre-roll was captured while idle, so its stats are folded in once here - a short
      // scan, off the key-up path entirely.
      preRoll.withUnsafeBufferPointer { _ = analyzer.append($0) }
      // Frames the pre-roll completed; onset_db starts reading after this many.
      preRollFrameCountInTurn = analyzer.frameLevels.count
      preRollRing.removeAll()
    }
    let chunkTarget = streamingChunkTargetBytes

    chunkCount = 0
    recordingStartTime = ProcessInfo.processInfo.systemUptime
    lastMeterUpdateTime = 0
    isRecording = true
    lock.unlock()

    // Immediately dispatch pre-roll audio to WebSocket so speech model receives head-start
    // audio - split into streaming-target-sized frames rather than one oversized payload
    // (the whole pre-roll still goes out right now; only the framing changes).
    if let chunk = immediatePreRollChunk {
      var offset = chunk.startIndex
      while offset < chunk.endIndex {
        let end =
          chunk.index(offset, offsetBy: chunkTarget, limitedBy: chunk.endIndex)
          ?? chunk.endIndex
        streamCapturedAudio(chunk.subdata(in: offset..<end))
        offset = end
      }
    }
  }

  /// How long the post-roll wait may sleep if no more audio arrives. Zero means every condition
  /// is already met and the wait may end now. New audio wakes the wait earlier, so this only has
  /// to name the next instant at which the passing of time alone changes the answer:
  ///
  /// - While quiet, the later of the end of the grace window and the minTrailSec floor.
  ///   minTrailSec exists so that even a fully banked window keeps a sliver of post-release
  ///   capture: a soft final fricative can sit under the threshold and a hardware buffer's
  ///   worth of it may still be in flight at key-up.
  /// - While speaking, the instant the last level reading goes stale and stops counting.
  /// - Always at most the maxTrailSec cap.
  static func postRollWakeDelay(
    now: TimeInterval, entryTime: TimeInterval, quietStart: TimeInterval?, graceSec: Double,
    minTrailSec: Double, maxTrailSec: Double, levelStaleAt: TimeInterval? = nil
  ) -> TimeInterval {
    let capRemaining = entryTime + maxTrailSec - now
    if capRemaining <= 0 { return 0 }
    guard let quietStart = quietStart else {
      guard let levelStaleAt, levelStaleAt > now else { return capRemaining }
      return min(levelStaleAt - now, capRemaining)
    }
    let quietRemaining = max(quietStart + graceSec, entryTime + minTrailSec) - now
    return min(max(0, quietRemaining), capRemaining)
  }

  /// The length of a post-roll that does not adapt to speech. A maximum of zero turns adaptation
  /// off and leaves the quiet window as the whole wait; a maximum shorter than the window wins,
  /// because it is the longest wait the setting promises.
  static func fixedPostRollMs(gracePeriodMs: Int, maxTrailMs: Int) -> Int {
    maxTrailMs > 0 ? min(gracePeriodMs, maxTrailMs) : gracePeriodMs
  }

  /// Ends the trailing-capture wait of the turn now finishing, or the one about to start
  /// waiting. Any thread. The next recording clears it.
  func cancelTrailingCapture() {
    lock.lock()
    trailingCaptureCancelled = true
    lock.broadcast()
    lock.unlock()
  }

  /// Why the wait must end regardless of the room, or nil. Caller holds `lock`.
  private var trailingCaptureStopLocked: String? {
    if trailingCaptureCancelled { return "cancelled" }
    return turnInterrupted ? "interrupted" : nil
  }

  /// Caller holds `lock`. Sleeps until audio arrives, the capture stops, or `delay` passes.
  /// May return early; the caller re-reads the monotonic clock.
  private func waitForAudio(_ delay: TimeInterval) {
    // A remainder below the timer's resolution must not spin the loop.
    _ = lock.wait(until: Date(timeIntervalSinceNow: max(0.000_1, delay)))
  }

  /// Whether a post-release level reading is speech. A stale reading is quiet. While the
  /// quiet window banked before release is unbroken, the configured line decides: that bank
  /// was judged on it, and a soft final word under the raised adaptive line must reset it
  /// rather than end capture at the floor. After the first reset, the adaptive line applies
  /// to the fresh post-release window.
  static func isTrailSpeaking(
    levelDb: Double, stale: Bool, bankedWindow: Bool, configuredDb: Double, adaptiveDb: Double
  ) -> Bool {
    guard !stale else { return false }
    return levelDb >= (bankedWindow ? configuredDb : adaptiveDb)
  }

  /// Ends the recording after its trailing capture. Blocks for up to `maxTrailMs`, so the caller
  /// must be on a queue nothing else depends on.
  func stopRecording(
    gracePeriodMs: Int, minTrailMs: Int, maxTrailMs: Int, silenceThresholdDb: Double,
    quietMarginDb: Double = 0
  ) -> CapturedAudio {
    // True hold duration is measured at entry, BEFORE the post-roll wait - otherwise the
    // grace period pads every tap past the caller's micro-click duration threshold.
    let stopRequestTime = ProcessInfo.processInfo.systemUptime

    // Capture finalization diagnostics for whichever branch below runs. All default
    // to the "no wait happened" values; the adaptive branch is the only one that overwrites
    // drainMs/bankedQuietMs/quietResets/trailPeakDb, matching CaptureFinalizeStats' own
    // "0/nil when that branch never ran" contract.
    var finalizeExit = "none"
    var finalizeDrainMs = 0.0
    var bankedQuietMs = 0.0
    var quietResets = 0
    var trailPeakDb: Double? = nil
    var quietThresholdDb: Double? = nil
    // The frames already sorted for the quiet line, so the noise floor only adds the rest.
    var sortedLevels = SortedLevels([])

    // The waits below are bounded by the monotonic clock, but a condition's own timeout follows
    // the wall clock, which can be set back while a wedged microphone signals nothing. This
    // wake-up keeps the bound honest.
    let backstop = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.lock.lock()
      self.lock.broadcast()
      self.lock.unlock()
    }
    defer { backstop.cancel() }

    // 1. Trailing capture: keep streaming while speech energy persists. gracePeriodMs is the
    // required continuous-quiet window; maxTrailMs the hard cap. maxTrailMs <= gracePeriodMs
    // degenerates to a fixed post-roll that still never exceeds the cap. A stale level
    // reading (engine stall) counts as quiet so a wedged tap can never hold the turn to the cap.
    if gracePeriodMs <= 0 {
      // Adaptation and fixed post-roll both disabled - no wait.
      finalizeExit = "none"
    } else if maxTrailMs <= gracePeriodMs {
      finalizeExit = "fixed"
      let wait =
        Double(Self.fixedPostRollMs(gracePeriodMs: gracePeriodMs, maxTrailMs: maxTrailMs)) / 1000
      DispatchQueue.global(qos: .userInteractive).asyncAfter(
        deadline: .now() + wait, execute: backstop)
      lock.lock()
      while true {
        if let stop = trailingCaptureStopLocked {
          finalizeExit = stop
          break
        }
        let remaining = stopRequestTime + wait - ProcessInfo.processInfo.systemUptime
        if remaining <= 0 { break }
        waitForAudio(remaining)
      }
      lock.unlock()
    } else {
      let graceSec = Double(gracePeriodMs) / 1000.0
      let maxTrailSec = Double(maxTrailMs) / 1000.0
      let minTrailSec = Double(minTrailMs) / 1000.0
      // Quiet banked BEFORE the release counts toward the window: most releases come
      // after the speaker has already finished, and the old floor of a full window
      // after key-up was ~250ms of pure wait on those turns (history p50 capture
      // finalize 290ms, min 283ms). The trailing sub-threshold 20ms frames give the
      // banked quiet without timestamps, PROVIDED the stats are current: drain the
      // processing queue first, or a backlog (blocked meter write) would leave loud
      // buffers unaccounted for while their frames get credited as quiet. After the
      // drain the only lag is the in-flight hardware buffer, which under-credits.
      let drainStart = ProcessInfo.processInfo.systemUptime
      audioProcessingQueue.sync {}
      finalizeDrainMs = (ProcessInfo.processInfo.systemUptime - drainStart) * 1000.0
      // Copy under the lock, sort after it.
      lock.lock()
      let turnFrames = analyzer.frameLevels
      lock.unlock()
      sortedLevels = SortedLevels(turnFrames)
      let quietDb = Self.quietThresholdDb(
        levels: sortedLevels, configuredDb: silenceThresholdDb, marginDb: quietMarginDb)
      quietThresholdDb = quietDb
      // Quiet banked before release is judged against the configured threshold, not the
      // adaptive line: a soft final syllable under the raised line must not count as banked
      // quiet, or a release during it could end capture at the floor. A noisy room then
      // banks little and waits out the full quiet window after release, under the adaptive
      // line, which still ends it well before the cap.
      var quietFrames = 0
      for db in turnFrames.reversed() {
        if db > silenceThresholdDb { break }
        quietFrames += 1
      }
      bankedQuietMs = Double(quietFrames) * 20.0
      var quietStart: CFAbsoluteTime? =
        quietFrames > 0 ? stopRequestTime - Double(quietFrames) * 0.02 : nil
      // True until the first post-release speaking reading. While it holds, the quiet window
      // started before release and fresh audio is judged on the same configured line.
      var bankedWindow = quietFrames > 0
      // Whether the iteration that will end up satisfying "quiet" was a stale level
      // reading, tracked as the loop runs so the classification below needs no re-derivation.
      var lastIterationStale = false
      DispatchQueue.global(qos: .userInteractive).asyncAfter(
        deadline: .now() + max(0, stopRequestTime + maxTrailSec - drainStart), execute: backstop)
      lock.lock()
      while true {
        if let stop = trailingCaptureStopLocked {
          finalizeExit = stop
          break
        }
        let now = ProcessInfo.processInfo.systemUptime
        let levelDb = lastLevelDb
        let levelStaleAt = lastLevelTime + Self.levelStaleSec

        trailPeakDb = trailPeakDb.map { max($0, levelDb) } ?? levelDb
        let stale = now >= levelStaleAt
        lastIterationStale = stale
        let speaking = Self.isTrailSpeaking(
          levelDb: levelDb, stale: stale, bankedWindow: bankedWindow,
          configuredDb: silenceThresholdDb, adaptiveDb: quietDb)
        if speaking {
          if quietStart != nil { quietResets += 1 }
          quietStart = nil
          bankedWindow = false
        } else if quietStart == nil {
          quietStart = now
        }

        let delay = Self.postRollWakeDelay(
          now: now, entryTime: stopRequestTime, quietStart: quietStart, graceSec: graceSec,
          minTrailSec: minTrailSec, maxTrailSec: maxTrailSec, levelStaleAt: levelStaleAt)
        if delay <= 0 {
          finalizeExit = Self.trailExitReason(
            now: now, entryTime: stopRequestTime, quietStart: quietStart, graceSec: graceSec,
            minTrailSec: minTrailSec, maxTrailSec: maxTrailSec,
            quietIsStale: lastIterationStale)
          break
        }
        waitForAudio(delay)
      }
      lock.unlock()

      let totalWaitMs = (ProcessInfo.processInfo.systemUptime - stopRequestTime) * 1000.0
      if totalWaitMs > Double(gracePeriodMs) + 1.0 {
        Log.debug(
          "AUDIO",
          "Trailing speech captured: +\(Int(totalWaitMs - Double(gracePeriodMs)))ms past post-roll")
      } else if totalWaitMs < Double(gracePeriodMs) - 1.0 {
        Log.debug(
          "AUDIO",
          "Post-roll shortened to \(Int(totalWaitMs))ms (\(quietFrames * 20)ms quiet banked before release)"
        )
      }
    }

    let trailWaitMs = (ProcessInfo.processInfo.systemUptime - stopRequestTime) * 1000.0

    return audioProcessingQueue.sync {
      finishRecording(
        stopRequestTime: stopRequestTime, silenceThresholdDb: silenceThresholdDb,
        finalizeExit: finalizeExit, finalizeDrainMs: finalizeDrainMs, trailWaitMs: trailWaitMs,
        bankedQuietMs: bankedQuietMs, quietResets: quietResets, trailPeakDb: trailPeakDb,
        quietThresholdDb: quietThresholdDb, sortedLevels: sortedLevels)
    }
  }

  private func finishRecording(
    stopRequestTime: CFAbsoluteTime, silenceThresholdDb: Double, finalizeExit: String,
    finalizeDrainMs: Double, trailWaitMs: Double, bankedQuietMs: Double, quietResets: Int,
    trailPeakDb: Double?, quietThresholdDb: Double?, sortedLevels: SortedLevels
  ) -> CapturedAudio {
    // The gate and final chunk delivery share the capture queue. A new hardware buffer
    // cannot send later audio ahead of the pre-roll or after the end-of-turn signal.
    lock.lock()
    isRecording = false

    // 3. Real captured byte count: taken before the silence flush below is appended, and
    // excluding the prepended pre-roll, so callers see genuine key-held speech audio only.
    let interrupted = turnInterrupted
    let capturedBytes = max(0, recordedPCMData.count - preRollBytesInTurn)

    // 4. Collect any trailing pending chunk; fired via onAudioChunk after the lock is released
    var trailingChunk: Data? = nil
    if !pendingChunkBuffer.isEmpty {
      trailingChunk = pendingChunkBuffer
      pendingChunkBuffer.removeAll(keepingCapacity: true)
    }

    // 5. Append the acoustic lookahead silence flush (SILENCE_FLUSH_MS; default 200ms =
    // 6,400 bytes @ 16kHz 16-bit mono). This satisfies the lookahead window speech
    // encoders need to finalize trailing words; appended AFTER stat accumulation stopped,
    // so the silence gate never sees it regardless of duration.
    let silenceData = Data(count: silenceFlushBytes)
    if !silenceData.isEmpty {
      recordedPCMData.append(silenceData)
    }

    let data = recordedPCMData
    let duration = stopRequestTime - recordingStartTime
    let chunks = chunkCount

    // Treat an absent measured peak like an all-zero clip so the commit gate fails closed.
    let maxSample = analyzer.sampleCount > 0 ? analyzer.peak : 0
    let peakDb = 20 * log10(max(Double(maxSample), 1.0) / 32768.0)
    let frameLevels = analyzer.frameLevels
    lock.unlock()
    // Outside the lock: a long clip carries thousands of frames, and the audio tap's next
    // write should not wait for them.
    var speechFrames = 0
    for db in frameLevels where db > silenceThresholdDb { speechFrames += 1 }
    // Whole-clip noise floor, from the same frames speechFrames just counted. The frames up to
    // the release were sorted for the quiet line; only the trailing ones are new.
    var levels = sortedLevels
    levels.merge(frameLevels[levels.values.count...])
    let noiseFloorDb = Self.noiseFloorDb(levels)

    let finalize = CaptureFinalizeStats(
      exit: finalizeExit, drainMs: finalizeDrainMs, trailWaitMs: trailWaitMs,
      bankedQuietMs: bankedQuietMs, quietResets: quietResets, trailPeakDb: trailPeakDb,
      noiseFloorDb: noiseFloorDb, quietThresholdDb: quietThresholdDb)

    // 7. Fire chunk callbacks outside the lock. Ordering preserved: trailing real audio first, then silence.

    if !interrupted, let trailing = trailingChunk {
      streamCapturedAudio(trailing)
    }
    if !interrupted, maxSample > 0, !silenceData.isEmpty {
      onAudioChunk?(silenceData)
    }

    Log.endMeter()
    return CapturedAudio(
      pcmData: data, duration: duration, chunkCount: chunks, capturedBytes: capturedBytes,
      peakDb: peakDb, speechFrames: speechFrames, interrupted: interrupted, finalize: finalize)
  }

  func stopEngine() {
    cancelTrailingCapture()
    // Keep the AVAudioEngine owner alive until queued hardware shutdown completes.
    lifecycle.suspend { [self] in withExtendedLifetime(self) {} }
  }
}
