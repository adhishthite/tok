// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AVFoundation
import AppKit
import AudioToolbox
import CoreAudio
import Darwin
import Foundation
import Synchronization

// CoreAudio is the sole producer. Only audioProcessingQueue consumes published slots.
final class TapRingBuffer: @unchecked Sendable {
  enum PushResult: Equatable {
    case pushed(shouldWake: Bool)
    case dropped(shouldWake: Bool)
    case closed
  }
  private final class Slot {
    let buffer: AVAudioPCMBuffer
    let planes: [AudioBuffer]
    let byteSizes: UnsafeMutableBufferPointer<UInt32>
    var frameLength: AVAudioFrameCount = 0
    var capturedAt: TimeInterval = 0
    init?(format: AVAudioFormat, frameCapacity: AVAudioFrameCount) {
      guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCapacity) else {
        return nil
      }
      // Snapshot addresses and capacities once. No AVFoundation setters on the tap.
      buffer.frameLength = frameCapacity
      planes = Array(UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList))
      guard !planes.isEmpty, planes.allSatisfy({ $0.mData != nil }) else { return nil }
      self.buffer = buffer
      byteSizes = .allocate(capacity: planes.count)
      buffer.frameLength = 0
    }
    deinit { byteSizes.deallocate() }
  }
  let epoch, generation: UInt64
  let format: AVAudioFormat
  let slotCount: Int
  let frameCapacity: AVAudioFrameCount
  let bufferListCount: Int
  // Scalar copy of `format`, so the tap compares plain values instead of AVAudioFormat objects.
  private let sampleRate: Double
  private let channelCount: AVAudioChannelCount
  private let commonFormat: AVAudioCommonFormat
  private let isInterleaved: Bool
  private let mask: UInt64
  private let slots: [Slot]
  private let writeIndex = Atomic<UInt64>(0)
  private let readIndex = Atomic<UInt64>(0)
  private let droppedCount = Atomic<UInt64>(0)
  private let closed = Atomic<Bool>(false)
  private let wakeupPending = Atomic<Bool>(false)
  init?(
    format: AVAudioFormat, frameCapacity: AVAudioFrameCount, slotCount: Int = 8, epoch: UInt64 = 0,
    generation: UInt64 = 0
  ) {
    precondition(
      slotCount > 0 && (slotCount & (slotCount - 1)) == 0, "slotCount must be a power of 2")
    var built: [Slot] = []
    built.reserveCapacity(slotCount)
    for _ in 0..<slotCount {
      guard let slot = Slot(format: format, frameCapacity: frameCapacity) else { return nil }
      built.append(slot)
    }
    (self.epoch, self.generation, self.format) = (epoch, generation, format)
    (self.slotCount, self.frameCapacity) = (slotCount, frameCapacity)
    (sampleRate, channelCount) = (format.sampleRate, format.channelCount)
    (commonFormat, isInterleaved) = (format.commonFormat, format.isInterleaved)
    bufferListCount = built[0].planes.count
    mask = UInt64(slotCount - 1)
    slots = built
  }
  var isClosed: Bool { closed.load(ordering: .acquiring) }
  func close() { closed.store(true, ordering: .releasing) }
  /// A route change can reach the tap before its configuration notification. Same-sized bytes at
  /// another rate or sample type would convert into plausible but corrupted audio.
  private func matches(_ other: AVAudioFormat) -> Bool {
    other.sampleRate == sampleRate && other.channelCount == channelCount
      && other.commonFormat == commonFormat && other.isInterleaved == isInterleaved
  }
  /// Producer-only (CoreAudio tap thread). Copies raw sample bytes into the next free slot.
  func push(buffer: AVAudioPCMBuffer, capturedAt: TimeInterval) -> PushResult {
    guard !isClosed else { return .closed }
    let frames = buffer.frameLength
    guard frames > 0 else { return .closed }
    let source = UnsafeMutableAudioBufferListPointer(
      UnsafeMutablePointer(mutating: buffer.audioBufferList))
    guard frames <= frameCapacity, source.count == bufferListCount, matches(buffer.format) else {
      return recordDrop()
    }
    let w = writeIndex.load(ordering: .relaxed)
    let r = readIndex.load(ordering: .acquiring)
    guard w &- r < UInt64(slotCount) else { return recordDrop() }
    let slot = slots[Int(w & mask)]
    for i in 0..<bufferListCount {
      let srcSize = source[i].mDataByteSize
      guard let src = source[i].mData, srcSize <= slot.planes[i].mDataByteSize else {
        return recordDrop()
      }
      if srcSize > 0 { memcpy(slot.planes[i].mData!, src, Int(srcSize)) }
      slot.byteSizes[i] = srcSize
    }
    (slot.frameLength, slot.capturedAt) = (frames, capturedAt)
    writeIndex.store(w &+ 1, ordering: .sequentiallyConsistent)
    // SeqCst pairs with drain()'s SeqCst clear/recheck so no wakeup is lost on ARM64.
    return .pushed(shouldWake: !wakeupPending.exchange(true, ordering: .sequentiallyConsistent))
  }
  private func recordDrop() -> PushResult {
    droppedCount.add(1, ordering: .sequentiallyConsistent)
    return .dropped(shouldWake: !wakeupPending.exchange(true, ordering: .sequentiallyConsistent))
  }
  /// Consumer-only (serial processing queue). Drains one snapshot of published slots and drops.
  func drainAvailable(
    handler: (AVAudioPCMBuffer, TimeInterval) -> Void, onDropped: (UInt64) -> Void
  ) {
    var r = readIndex.load(ordering: .relaxed)
    let w = writeIndex.load(ordering: .acquiring)
    while r != w {
      let slot = slots[Int(r & mask)]
      slot.buffer.frameLength = slot.frameLength
      let dst = UnsafeMutableAudioBufferListPointer(slot.buffer.mutableAudioBufferList)
      for i in 0..<slot.planes.count { dst[i].mDataByteSize = slot.byteSizes[i] }
      handler(slot.buffer, slot.capturedAt)
      r &+= 1
      readIndex.store(r, ordering: .releasing)
    }
    let dropped = droppedCount.exchange(0, ordering: .acquiringAndReleasing)
    if dropped > 0 { onDropped(dropped) }
  }
  /// Consumer-only. Drains until empty under the SeqCst wakeup handshake.
  func drain(handler: (AVAudioPCMBuffer, TimeInterval) -> Void, onDropped: (UInt64) -> Void) {
    while true {
      drainAvailable(handler: handler, onDropped: onDropped)
      wakeupPending.store(false, ordering: .sequentiallyConsistent)
      let hasMore =
        readIndex.load(ordering: .relaxed) != writeIndex.load(ordering: .sequentiallyConsistent)
        || droppedCount.load(ordering: .sequentiallyConsistent) != 0
      if !hasMore { return }
      if wakeupPending.exchange(true, ordering: .sequentiallyConsistent) { return }
    }
  }
}

// Snapshots retain the box. A unique owner can wipe and recycle the same allocation.
final class RecordingBox {
  private(set) var ptr: UnsafeMutableRawPointer
  private(set) var capacity: Int
  private(set) var count: Int = 0
  init(capacity: Int = 0) {
    let cap = max(1, capacity)
    self.ptr = .allocate(byteCount: cap, alignment: 16)
    self.capacity = cap
  }

  convenience init(copying data: Data) {
    self.init(capacity: data.count)
    data.withUnsafeBytes(append)
  }
  func append(_ bytes: UnsafeRawBufferPointer) {
    guard let base = bytes.baseAddress, !bytes.isEmpty else { return }
    let needed = count + bytes.count
    if needed > capacity {
      var nextCap = max(capacity, 4096)
      while nextCap < needed { nextCap *= 2 }
      let next = UnsafeMutableRawPointer.allocate(byteCount: nextCap, alignment: 16)
      if count > 0 { memcpy(next, ptr, count) }
      wipeAll()
      ptr.deallocate()
      ptr = next
      capacity = nextCap
    }
    memcpy(ptr.advanced(by: count), base, bytes.count)
    count = needed
  }
  // Count only grows between wipes.
  func zeroAndReset() {
    wipeAll()
    count = 0
  }
  func makeSharedData() -> Data {
    guard count > 0 else { return Data() }
    // Avoid closure allocation for payloads that fit inline in Swift `Data`.
    if count <= 14 { return Data(bytes: ptr, count: count) }
    return Data(
      bytesNoCopy: ptr, count: count, deallocator: .custom { _, _ in withExtendedLifetime(self) {} }
    )
  }
  private func wipeAll() { if count > 0 { memset_s(ptr, capacity, 0, count) } }
  deinit {
    wipeAll()
    ptr.deallocate()
  }
}

final class AudioCaptureEngine {
  private var uptime: Double { ProcessInfo.processInfo.systemUptime }
  let audioEngine = AVAudioEngine()
  private var audioConverter: AVAudioConverter?
  private var reusableOutputBuffer: AVAudioPCMBuffer?
  private var activeTapRing: TapRingBuffer?
  private var activeTapWakeSource: DispatchSourceUserDataOr?
  private let targetFormat: AVAudioFormat
  let audioProcessingQueue = DispatchQueue(
    label: "com.adhishthite.tok.audioProcessing", qos: .userInteractive)
  // Condition so the trailing-capture wait sleeps until new audio lands instead of polling.
  let lock = NSCondition()
  var isRecording: Bool = false
  var isEngineRunning: Bool { lifecycle.healthy }
  private var tapInstalled = false
  private var notificationObservers: [NSObjectProtocol] = []
  private var bufferEpoch: UInt64 = 0
  var turnInterrupted = false
  private var interruptionNotified = false
  // Health goes directly to lifecycle.queue so main-thread stalls cannot age live buffers.
  lazy var healthDelivery = QueueDelivery<(UInt64, TimeInterval)>(queue: lifecycle.queue) {
    [weak self] value in self?.lifecycle.receivedBufferOnQueue(generation: value.0, at: value.1)
  }
  private lazy var overloadDelivery = MainQueueDelivery<UInt64> { [weak self] epoch in
    guard let self else { return }
    let current = lock.withLock { self.bufferEpoch == epoch && self.turnInterrupted }
    if current { self.interruptCapture("Microphone audio processing could not keep up") }
  }
  var onCaptureInterrupted: ((String) -> Void)?
  lazy var lifecycle = MicrophoneLifecycle(
    rebuild: { [weak self] in self?.rebuildHardware() ?? false },
    stop: { [weak self] in self?.stopHardware() },
    running: { [weak self] in self?.audioEngine.isRunning ?? false },
    interrupted: { [weak self] reason in self?.interruptCapture(reason) })
  // Also accessed by callers already holding the condition. Always acquire this lock last.
  private let recordingLock = NSLock()
  private(set) var recordingBox: RecordingBox?
  var recordedPCMData: Data {
    get { recordingLock.withLock { recordingBox?.makeSharedData() ?? Data() } }
    set { setRecordedPCMLocked(newValue) }
  }
  func setRecordedPCMLocked(_ data: Data) {
    recordingLock.withLock {
      if !data.isEmpty {
        recordingBox = RecordingBox(copying: data)
      } else if isKnownUniquelyReferenced(&recordingBox), let box = recordingBox,
        box.capacity <= Self.maxRetainedRecordingBytes
      {
        box.zeroAndReset()
      } else {
        recordingBox = nil
      }
    }
  }
  @discardableResult private func appendRecording(_ bytes: UnsafeRawBufferPointer) -> Int {
    recordingLock.withLock {
      if recordingBox == nil {
        recordingBox = RecordingBox(capacity: 32_000)
      } else if !isKnownUniquelyReferenced(&recordingBox) {
        recordingBox = RecordingBox(copying: recordingBox!.makeSharedData())
      }
      recordingBox!.append(bytes)
      return recordingBox!.count
    }
  }
  func releaseRecordedAudio() { lock.withLock { if !isRecording { recordedPCMData = Data() } } }
  private var chunkCount: Int = 0
  var recordingStartTime: CFAbsoluteTime = 0
  private var lastMeterUpdateTime: CFAbsoluteTime = 0
  private var lastLevelDb: Double = -120.0
  private var lastLevelTime: CFAbsoluteTime = 0
  private var trailingCaptureCancelled = false
  private typealias Chunk = (data: Data, levels: [Double])
  // While pre-roll is queued, hold any live chunks from a drain already in flight.
  private var deferred: [Chunk]?
  private var chunkTurnEpoch: UInt64 = 0
  var preRollRing: PreRollRing
  private let preRollSeconds: TimeInterval
  private var preRollBytesInTurn = 0
  private var preRollFrameCountInTurn = 0
  // Streaming chunk accumulator, kept uniquely referenced so removeAll(keepingCapacity:) never
  // triggers copy-on-write.
  private var pendingChunkBuffer = Data()
  private var streamingChunkTargetBytes: Int
  private var silenceFlushBytes: Int
  var analyzer = PCMAnalyzer()
  static let maxRetainedRecordingBytes = 1_048_576
  /// Explicit opt-in for 10 Hz terminal/diagnostic meters; off by default so recording does not
  /// flood `@Observable` diagnostics on main.
  static var meterLoggingEnabled: Bool = {
    let process = ProcessInfo.processInfo
    return process.arguments.contains("--meter") || process.environment["TOK_DEBUG_METER"] == "1"
  }()
  private static let levelStaleSec = 0.30
  static let quietSpeechHeadroomDb = 12.0
  var onAudioChunk: ((Data) -> Void)?
  /// When set, called INSTEAD of `onAudioChunk` with the 20 ms frame levels (dBFS) finished since
  /// the previous chunk (empty for synthetic silence).
  var onAudioChunkLevels: ((Data, [Double]) -> Void)?
  var onAudioLevel: ((Double) -> Void)?
  var preRollMsUsedInTurn: Double { lock.withLock { Double(preRollBytesInTurn) / 32 } }
  var onsetDbInTurn: Double? {
    lock.withLock {
      Self.onsetDb(frames: analyzer.frameLevels, preRollFrameCount: preRollFrameCountInTurn)
    }
  }
  static func onsetDb(frames: [Double], preRollFrameCount: Int) -> Double? {
    frames.dropFirst(max(0, preRollFrameCount)).prefix(5).max()
  }
  static func quietThresholdDb(frames: [Double], configuredDb: Double, marginDb: Double) -> Double {
    quietThresholdDb(levels: SortedLevels(frames), configuredDb: configuredDb, marginDb: marginDb)
  }
  static func quietThresholdDb(levels: SortedLevels, configuredDb: Double, marginDb: Double)
    -> Double
  {
    guard marginDb > 0, levels.values.count >= 10 else { return configuredDb }
    let floor = levels.percentile(0.10)
    let speech = levels.percentile(0.90)
    return max(configuredDb, min(floor + marginDb, speech - quietSpeechHeadroomDb))
  }
  static func noiseFloorDb(frames: [Double]) -> Double? { noiseFloorDb(SortedLevels(frames)) }
  static func noiseFloorDb(_ levels: SortedLevels) -> Double? {
    levels.values.count >= 10 ? levels.percentile(0.10) : nil
  }
  static func trailExitReason(
    now: TimeInterval, entryTime: TimeInterval, quietStart: TimeInterval?, graceSec: Double,
    minTrailSec: Double, maxTrailSec: Double, quietIsStale: Bool
  ) -> String {
    if entryTime + maxTrailSec - now <= 0 { return "cap" }
    if let quietStart, quietStart + graceSec - now <= 0, entryTime + minTrailSec - now <= 0 {
      return quietIsStale ? "quiet_stale" : "quiet"
    }
    return "cap"
  }
  private var inputSnapshot: InputDeviceCatalog.Device?
  var currentInput: InputDeviceCatalog.Device? { lock.withLock { inputSnapshot } }
  private let preferredInputDevice: String
  private var autoInput: Bool { preferredInputDevice.lowercased() == "auto" }
  private var pendingReselect = false  // Hardware queue only.
  init(
    preRollMs: Int = 400, chunkMs: Int = 100, silenceFlushMs: Int = 200, inputDevice: String = ""
  ) {
    self.preferredInputDevice = inputDevice
    self.targetFormat = AVAudioFormat(
      commonFormat: .pcmFormatInt16, sampleRate: 16000.0, channels: 1, interleaved: true)!
    self.preRollRing = PreRollRing(capacity: max(0, preRollMs * 16))
    self.preRollSeconds = Double(max(0, preRollMs)) / 1000.0
    let chunkTarget = Self.chunkBytes(milliseconds: chunkMs)
    self.streamingChunkTargetBytes = chunkTarget
    self.silenceFlushBytes = Self.silenceBytes(milliseconds: silenceFlushMs)
    self.pendingChunkBuffer.reserveCapacity(max(chunkTarget * 2, 4096))
  }
  private static func chunkBytes(milliseconds: Int) -> Int { max(640, milliseconds * 32) }
  private static func silenceBytes(milliseconds: Int) -> Int { max(0, milliseconds * 32) }
  func applyStreaming(chunkMs: Int, silenceFlushMs: Int) {
    lock.withLock {
      let target = Self.chunkBytes(milliseconds: chunkMs)
      if target > streamingChunkTargetBytes { pendingChunkBuffer.reserveCapacity(target * 2) }
      streamingChunkTargetBytes = target
      silenceFlushBytes = Self.silenceBytes(milliseconds: silenceFlushMs)
    }
  }
  func setup(startImmediately: Bool = true) -> Bool {
    _ = lifecycle
    _ = healthDelivery
    _ = overloadDelivery
    notificationObservers.append(
      NotificationCenter.default.addObserver(
        forName: .AVAudioEngineConfigurationChange, object: audioEngine, queue: .main
      ) { [weak self] _ in self?.lifecycle.configurationChanged() })
    if autoInput {
      notificationObservers.append(
        NotificationCenter.default.addObserver(
          forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.reselectForLidState() })
    }
    if startImmediately { lifecycle.start() }
    return true
  }
  deinit {
    for observer in notificationObservers { NotificationCenter.default.removeObserver(observer) }
    activeTapWakeSource?.cancel()
    activeTapWakeSource = nil
  }
  private func installTap(
    on inputNode: AVAudioInputNode, format: AVAudioFormat, ring: TapRingBuffer,
    wakeSource: DispatchSourceUserDataOr
  ) {
    inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
      let capturedAt = ProcessInfo.processInfo.systemUptime
      switch ring.push(buffer: buffer, capturedAt: capturedAt) {
      case .pushed(let shouldWake), .dropped(let shouldWake):
        if shouldWake { wakeSource.or(data: 1) }
      case .closed: return
      }
    }
  }
  private func drainTapRing(_ ring: TapRingBuffer, loopUntilEmpty: Bool) {
    func handle(_ buffer: AVAudioPCMBuffer, _ time: TimeInterval) {
      processIncomingBufferOnQueue(buffer, generation: ring.generation, capturedAt: time)
    }
    func drop(_ dropped: UInt64) {
      discardFailedBuffer()
      Log.warn("MIC", "Dropped \(dropped) audio buffer(s) (ring overflow or format mismatch).")
    }
    if loopUntilEmpty {
      ring.drain(handler: handle, onDropped: drop)
    } else {
      ring.drainAvailable(handler: handle, onDropped: drop)
    }
  }
  private func drainActiveTapRingOnQueue() {
    if let ring = activeTapRing { drainTapRing(ring, loopUntilEmpty: false) }
  }
  func reselectForLidState() { lifecycle.queue.async { [self] in reselectOnHardwareQueue() } }
  private func reselectOnHardwareQueue() {
    guard autoInput else { return }
    let devices = InputDeviceCatalog.inputDevices()
    guard let target = targetInput(in: devices), let unit = audioEngine.inputNode.audioUnit,
      activeDevice(of: unit) != target.id
    else { return }
    pendingReselect = lock.withLock { isRecording }
    if !pendingReselect { lifecycle.configurationChanged() }
  }
  func applyPendingReselect() {
    lifecycle.queue.async { [self] in if pendingReselect { reselectOnHardwareQueue() } }
  }
  private func interruptCapture(_ reason: String) {
    let notify = lock.withLock {
      guard isRecording else { return false }
      defer { interruptionNotified = true }
      turnInterrupted = true
      lock.broadcast()
      return !interruptionNotified
    }
    if notify { onCaptureInterrupted?(reason) }
  }
  private func stopHardware() {
    audioEngine.stop()
    if tapInstalled {
      audioEngine.inputNode.removeTap(onBus: 0)
      tapInstalled = false
    }
    // Drop render state bound to the old device. A rebuild on a device with another sample rate or
    // channel layout can otherwise raise an Objective-C exception, which Swift cannot catch.
    audioEngine.reset()
    // Close the ring before clearing on audioProcessingQueue so late tap callbacks return cleanly.
    audioProcessingQueue.sync {
      activeTapRing?.close()
      activeTapWakeSource?.cancel()
      activeTapWakeSource = nil
      lock.lock()
      bufferEpoch &+= 1
      chunkTurnEpoch &+= 1
      deferred = nil
      preRollRing.removeAll()
      lock.unlock()
      (activeTapRing, audioConverter, reusableOutputBuffer) = (nil, nil, nil)
    }
  }
  private func rebuildHardware() -> Bool {
    let inputNode = audioEngine.inputNode
    applyInputDeviceSelection()
    let inputFormat = inputNode.outputFormat(forBus: 0)
    guard inputFormat.sampleRate.isFinite, inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
      let converter = AVAudioConverter(from: inputFormat, to: targetFormat)
    else {
      Log.warn("MIC", "Microphone format unavailable; recovery will retry.")
      return false
    }
    let slotFrames = AVAudioFrameCount(max(8192, Int((inputFormat.sampleRate * 0.25).rounded(.up))))
    let epoch = lock.withLock { bufferEpoch }
    guard
      let ring = TapRingBuffer(
        format: inputFormat, frameCapacity: slotFrames, slotCount: 8, epoch: epoch,
        generation: lifecycle.generation)
    else {
      Log.warn("MIC", "Microphone buffer allocation failed; recovery will retry.")
      return false
    }
    let wakeSource = audioProcessingQueue.sync {
      let source = DispatchSource.makeUserDataOrSource(queue: audioProcessingQueue)
      source.setEventHandler { [weak self] in
        guard let self, self.activeTapRing === ring else { return }
        self.drainTapRing(ring, loopUntilEmpty: true)
      }
      source.resume()
      self.activeTapRing?.close()
      self.activeTapWakeSource?.cancel()
      self.activeTapRing = ring
      self.activeTapWakeSource = source
      self.audioConverter = converter
      return source
    }
    installTap(on: inputNode, format: inputFormat, ring: ring, wakeSource: wakeSource)
    tapInstalled = true
    audioEngine.prepare()
    do {
      try audioEngine.start()
      return true
    } catch {
      audioProcessingQueue.sync {
        ring.close()
        if self.activeTapRing === ring {
          self.activeTapWakeSource?.cancel()
          self.activeTapWakeSource = nil
          self.activeTapRing = nil
        }
      }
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
  private func applyInputDeviceSelection() {
    let devices = InputDeviceCatalog.inputDevices()
    let unit = audioEngine.inputNode.audioUnit
    if let match = targetInput(in: devices) {
      if let unit, activeDevice(of: unit) != match.id {
        var id = match.id
        let status = AudioUnitSetProperty(
          unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &id,
          UInt32(MemoryLayout<AudioDeviceID>.size))
        if status != noErr {
          Log.warn("MIC", "Could not pin input to \(match.label) (OSStatus \(status)).")
        }
      }
    } else if !autoInput && !preferredInputDevice.isEmpty {
      let names = devices.map(\.name).joined(separator: ", ")
      Log.warn("MIC", "No match for \(preferredInputDevice); using default. Available: \(names)")
    }
    let selected =
      unit.flatMap(activeDevice).map { id in
        devices.first { $0.id == id }
          ?? InputDeviceCatalog.describe(
            id, isDefault: id == InputDeviceCatalog.defaultInputDevice())
      } ?? devices.first(where: \.isDefault)
    lock.withLock { inputSnapshot = selected }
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
    if !lock.withLock({ isRecording }) { lifecycle.suspend(completion: completion) }
  }
  func ensureReady(completion: @escaping (Bool) -> Void) { lifecycle.ensureReady(completion) }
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
    _ inputBuffer: AVAudioPCMBuffer, generation: UInt64, capturedAt: TimeInterval
  ) {
    guard let converter = audioConverter, inputBuffer.format == converter.inputFormat,
      inputBuffer.format.sampleRate.isFinite, inputBuffer.format.sampleRate > 0
    else { return discardFailedBuffer() }
    let ratio = 16000.0 / inputBuffer.format.sampleRate
    let outCapacity = AVAudioFrameCount(Double(inputBuffer.frameLength) * ratio + 64)
    if reusableOutputBuffer == nil || reusableOutputBuffer!.frameCapacity < outCapacity {
      reusableOutputBuffer = AVAudioPCMBuffer(
        pcmFormat: targetFormat, frameCapacity: max(outCapacity, 2048))
    }
    guard let outputBuffer = reusableOutputBuffer else { return discardFailedBuffer() }
    outputBuffer.frameLength = 0
    var error: NSError?
    var consumed = false
    let status = converter.convert(to: outputBuffer, error: &error) { _, outStatus in
      if !consumed {
        consumed = true
        outStatus.pointee = .haveData
        return inputBuffer
      }
      outStatus.pointee = .noDataNow
      return nil
    }
    guard status != .error, error == nil else { return discardFailedBuffer() }
    if outputBuffer.frameLength > 0, let int16Pointer = outputBuffer.int16ChannelData?[0] {
      healthDelivery.submit((generation, capturedAt))
      receive(
        UnsafeBufferPointer(start: int16Pointer, count: Int(outputBuffer.frameLength)),
        capturedAt: capturedAt)
    }
  }
  private func takeChunkLocked() -> Chunk? {
    guard !pendingChunkBuffer.isEmpty else { return nil }
    // Snapshot explicitly so the accumulator stays unique and keeps its capacity.
    defer { pendingChunkBuffer.removeAll(keepingCapacity: true) }
    let levels = analyzer.drainChunkFrameLevels()
    guard analyzer.drainChunkPeak() > 0 else { return nil }
    return (pendingChunkBuffer.withUnsafeBytes { Data($0) }, levels)
  }
  func receive(_ samples: UnsafeBufferPointer<Int16>, capturedAt: TimeInterval? = nil) {
    var chunk: Chunk?
    var meter: (db: Double, elapsed: Double, kb: Double, count: Int)?
    lock.withLock {
      guard isRecording else { return preRollRing.append(samples) }
      if let capturedAt, capturedAt < recordingStartTime - preRollSeconds { return }
      guard !turnInterrupted else { return }
      let bytes = UnsafeRawBufferPointer(samples)
      let count = appendRecording(bytes)
      pendingChunkBuffer.append(contentsOf: bytes)
      chunkCount += 1
      lastLevelDb = analyzer.append(samples)
      lastLevelTime = uptime
      lock.broadcast()
      if lastLevelTime - lastMeterUpdateTime > 0.1 {
        lastMeterUpdateTime = lastLevelTime
        meter = (lastLevelDb, lastLevelTime - recordingStartTime, Double(count) / 1024, chunkCount)
      }
      if pendingChunkBuffer.count >= streamingChunkTargetBytes, let next = takeChunkLocked() {
        if deferred == nil { chunk = next } else { deferred?.append(next) }
      }
    }
    if let chunk { stream(chunk) }
    guard let meter else { return }
    onAudioLevel?(meter.db)
    if Self.meterLoggingEnabled {
      let n = Int((min(1, max(0, (meter.db + 50) / 50)) * 12).rounded())
      let bars = String(repeating: "█", count: n) + String(repeating: "░", count: 12 - n)
      Log.meter(
        String(
          format: "🎙️  RECORDING [\(bars)] %5.1f dB | %.2fs | %.1f KB streamed (#%ld)", meter.db,
          meter.elapsed, meter.kb, meter.count))
    }
  }
  func streamCapturedAudio(_ pcm: Data) { if PCMAnalyzer.hasNonZero(pcm) { stream((pcm, [])) } }
  private func stream(_ chunk: Chunk) {
    if let onAudioChunkLevels {
      onAudioChunkLevels(chunk.data, chunk.levels)
    } else {
      onAudioChunk?(chunk.data)
    }
  }
  func discardFailedBuffer() {
    let epoch = lock.withLock {
      if isRecording {
        turnInterrupted = true
        lock.broadcast()
      }
      return bufferEpoch
    }
    overloadDelivery.submit(epoch)
  }
  @discardableResult static func recycleRecording(_ recording: inout Data, shared: Bool = false)
    -> Bool
  {
    let count = recording.count
    if !shared, count > 0 {
      recording.withUnsafeMutableBytes { raw in
        if let base = raw.baseAddress { memset_s(base, raw.count, 0, raw.count) }
      }
    }
    guard !shared, count <= maxRetainedRecordingBytes else {
      recording = Data()
      return true
    }
    recording.removeAll(keepingCapacity: true)
    return false
  }
  @discardableResult func startRecording() -> Bool {
    guard isEngineRunning else { return false }
    beginRecording(async: true)
    return true
  }
  func startRecordingOnQueue() { beginRecording(async: false) }
  private func beginRecording(async: Bool) {
    lock.lock()
    (turnInterrupted, interruptionNotified, trailingCaptureCancelled) = (false, false, false)
    recordedPCMData = Data()
    pendingChunkBuffer.removeAll(keepingCapacity: true)
    analyzer.reset()
    chunkTurnEpoch &+= 1
    let epoch = chunkTurnEpoch
    let target = streamingChunkTargetBytes
    let samples = preRollRing.samples
    let data = samples.withUnsafeBytes { Data($0) }
    if !samples.isEmpty {
      samples.withUnsafeBytes { _ = appendRecording($0) }
      samples.withUnsafeBufferPointer { _ = analyzer.append($0) }
      preRollRing.removeAll()
    }
    let levels = analyzer.drainChunkFrameLevels()
    _ = analyzer.drainChunkPeak()
    (preRollBytesInTurn, preRollFrameCountInTurn) = (data.count, levels.count)
    deferred = async && !data.isEmpty ? [] : nil
    (chunkCount, recordingStartTime, lastMeterUpdateTime, isRecording) = (0, uptime, 0, true)
    lock.unlock()
    guard !data.isEmpty else { return }
    // A hardware stop, configuration change or new turn can land between any two chunks.
    let isCurrent = { [self] in
      lock.withLock { epoch == chunkTurnEpoch && isRecording && !turnInterrupted }
    }
    let deliver = { [self] in
      var first = 0
      for start in stride(from: 0, to: data.count, by: target) {
        let end = min(start + target, data.count)
        let last = min(levels.count, end / (2 * PCMAnalyzer.frameSamples))
        guard isCurrent() else { break }
        let part = data.subdata(in: start..<end)
        if PCMAnalyzer.hasNonZero(part) { stream((part, Array(levels[first..<last]))) }
        first = last
      }
      // Both receive and deliver run on the serial processing queue.
      guard async else { return }
      let batch: [Chunk]? = lock.withLock {
        guard epoch == chunkTurnEpoch else { return nil }
        defer { deferred = nil }
        return deferred
      }
      for chunk in batch ?? [] {
        guard isCurrent() else { return }
        stream(chunk)
      }
    }
    if async { audioProcessingQueue.async { deliver() } } else { deliver() }
  }
  static func postRollWakeDelay(
    now: TimeInterval, entryTime: TimeInterval, quietStart: TimeInterval?, graceSec: Double,
    minTrailSec: Double, maxTrailSec: Double, levelStaleAt: TimeInterval? = nil
  ) -> TimeInterval {
    let capRemaining = entryTime + maxTrailSec - now
    if capRemaining <= 0 { return 0 }
    guard let quietStart else {
      guard let levelStaleAt, levelStaleAt > now else { return capRemaining }
      return min(levelStaleAt - now, capRemaining)
    }
    let quietRemaining = max(quietStart + graceSec, entryTime + minTrailSec) - now
    return min(max(0, quietRemaining), capRemaining)
  }
  static func fixedPostRollMs(gracePeriodMs: Int, maxTrailMs: Int) -> Int {
    maxTrailMs > 0 ? min(gracePeriodMs, maxTrailMs) : gracePeriodMs
  }
  func cancelTrailingCapture() {
    lock.withLock {
      trailingCaptureCancelled = true
      lock.broadcast()
    }
  }
  private var trailingCaptureStopLocked: String? {
    if trailingCaptureCancelled { return "cancelled" }
    return turnInterrupted ? "interrupted" : nil
  }
  private func waitForAudio(_ delay: TimeInterval) {
    _ = lock.wait(until: Date(timeIntervalSinceNow: max(0.000_1, delay)))
  }
  static func isTrailSpeaking(
    levelDb: Double, stale: Bool, bankedWindow: Bool, configuredDb: Double, adaptiveDb: Double
  ) -> Bool {
    guard !stale else { return false }
    return levelDb >= (bankedWindow ? configuredDb : adaptiveDb)
  }
  func stopRecording(
    gracePeriodMs: Int, minTrailMs: Int, maxTrailMs: Int, silenceThresholdDb: Double,
    quietMarginDb: Double = 0
  ) -> CapturedAudio {
    let start = uptime
    let grace = Double(gracePeriodMs) / 1000
    let minimum = Double(minTrailMs) / 1000
    let adaptive = gracePeriodMs > 0 && maxTrailMs > gracePeriodMs
    let fixed = Self.fixedPostRollMs(gracePeriodMs: gracePeriodMs, maxTrailMs: maxTrailMs)
    let cap = Double(adaptive ? maxTrailMs : fixed) / 1000
    var drain = 0.0
    var banked = 0.0
    var resets = 0
    var peak: Double?
    var threshold: Double?
    var sorted = SortedLevels([])
    var exit = "none"
    if gracePeriodMs > 0 {
      if adaptive {
        let before = uptime
        audioProcessingQueue.sync { drainActiveTapRingOnQueue() }
        drain = (uptime - before) * 1000
        let frames = lock.withLock { analyzer.frameLevels }
        sorted = SortedLevels(frames)
        threshold = Self.quietThresholdDb(
          levels: sorted, configuredDb: silenceThresholdDb, marginDb: quietMarginDb)
        banked = Double(frames.reversed().prefix { $0 <= silenceThresholdDb }.count) * 20
      }
      var banking = banked > 0
      var quiet: Double? = banking ? start - banked / 1000 : nil
      let backstop = DispatchWorkItem { [lock] in lock.withLock { lock.broadcast() } }
      defer { backstop.cancel() }
      DispatchQueue.global(qos: .userInteractive).asyncAfter(
        deadline: .now() + max(0, start + cap - uptime), execute: backstop)
      exit = lock.withLock {
        while true {
          if let stop = trailingCaptureStopLocked { return stop }
          let now = uptime
          guard let threshold else {
            if now >= start + cap { return "fixed" }
            waitForAudio(start + cap - now)
            continue
          }
          let staleAt = lastLevelTime + Self.levelStaleSec
          peak = max(peak ?? lastLevelDb, lastLevelDb)
          if Self.isTrailSpeaking(
            levelDb: lastLevelDb, stale: now >= staleAt, bankedWindow: banking,
            configuredDb: silenceThresholdDb, adaptiveDb: threshold)
          {
            if quiet != nil { resets += 1 }
            (quiet, banking) = (nil, false)
          } else if quiet == nil {
            quiet = now
          }
          let delay = Self.postRollWakeDelay(
            now: now, entryTime: start, quietStart: quiet, graceSec: grace, minTrailSec: minimum,
            maxTrailSec: cap, levelStaleAt: staleAt)
          if delay <= 0 {
            return Self.trailExitReason(
              now: now, entryTime: start, quietStart: quiet, graceSec: grace, minTrailSec: minimum,
              maxTrailSec: cap, quietIsStale: now >= staleAt)
          }
          waitForAudio(delay)
        }
      }
    }
    let waited = (uptime - start) * 1000
    if adaptive, abs(waited - Double(gracePeriodMs)) > 1 {
      Log.debug(
        "AUDIO", "Post-roll \(Int(waited))ms (\(Int(banked))ms quiet banked before release)")
    }
    return audioProcessingQueue.sync {
      drainActiveTapRingOnQueue()
      lock.lock()
      isRecording = false
      let interrupted = turnInterrupted
      let trailing = takeChunkLocked()
      let padding = Data(count: silenceFlushBytes)
      if !padding.isEmpty { padding.withUnsafeBytes { _ = appendRecording($0) } }
      let pcm = recordedPCMData
      let captured = max(0, pcm.count - padding.count - preRollBytesInTurn)
      let duration = start - recordingStartTime
      let chunks = chunkCount
      let amplitude = analyzer.sampleCount > 0 ? analyzer.peak : 0
      let frames = analyzer.frameLevels
      lock.unlock()
      sorted.merge(frames[sorted.values.count...])
      let stats = CaptureFinalizeStats(
        exit: exit, drainMs: drain, trailWaitMs: waited, bankedQuietMs: banked, quietResets: resets,
        trailPeakDb: peak, noiseFloorDb: Self.noiseFloorDb(sorted), quietThresholdDb: threshold)
      if !interrupted, let trailing { stream(trailing) }
      if !interrupted, amplitude > 0, !padding.isEmpty { stream((padding, [])) }
      if Self.meterLoggingEnabled { Log.endMeter() }
      return CapturedAudio(
        pcmData: pcm, duration: duration, chunkCount: chunks, capturedBytes: captured,
        peakDb: 20 * log10(max(Double(amplitude), 1) / 32768),
        speechFrames: frames.count { $0 > silenceThresholdDb }, interrupted: interrupted,
        finalize: stats)
    }
  }
  func stopEngine() {
    cancelTrailingCapture()
    lifecycle.suspend { [self] in withExtendedLifetime(self) {} }
  }
}
