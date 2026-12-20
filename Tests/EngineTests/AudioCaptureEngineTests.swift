// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AVFoundation
import Foundation
import XCTest

@testable import TokEngine

final class AudioCaptureEngineTests: XCTestCase {
  private func makePCMBuffer(
    format: AVAudioFormat, frameCount: AVAudioFrameCount, fill: Float
  ) throws -> AVAudioPCMBuffer {
    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
    buffer.frameLength = frameCount
    let channels = Int(format.channelCount)
    if let floats = buffer.floatChannelData {
      for ch in 0..<channels {
        for i in 0..<Int(frameCount) { floats[ch][i] = fill }
      }
    }
    return buffer
  }

  func testCapturedAudioOnlyStreamsChunksWithNonzeroSamples() {
    let capture = AudioCaptureEngine()
    var streamed: [Data] = []
    capture.onAudioChunk = { streamed.append($0) }
    capture.streamCapturedAudio(Data())
    capture.streamCapturedAudio(Data(count: 3200))
    let speech = Data([0, 0, 0, 128])
    capture.streamCapturedAudio(speech)
    XCTAssertEqual(streamed, [speech])
  }

  func testMutedAndMissingPeakBothReachTheSilenceGate() throws {
    for hasSamples in [false, true] {
      let capture = AudioCaptureEngine()
      capture.fixtureRejectedCapture(silent: hasSamples)
      capture.recordedPCMData = Data(count: 32000)
      var streamed: [Data] = []
      capture.onAudioChunk = { streamed.append($0) }
      let result = capture.stopRecording(
        gracePeriodMs: 0, minTrailMs: 0, maxTrailMs: 0, silenceThresholdDb: -40)
      XCTAssertEqual(result.capturedBytes, 32000)
      XCTAssertLessThan(try XCTUnwrap(result.peakDb), -70)
      XCTAssertEqual(result.speechFrames, 0)
      XCTAssertTrue(streamed.isEmpty)
    }
  }

  func testMeterLoggingDefaultsToOff() {
    XCTAssertFalse(AudioCaptureEngine.meterLoggingEnabled)
  }

  func testPCMAnalyzerHasNonZeroMatchesByteScan() {
    let cases: [Data] = [
      Data(),
      Data(count: 1),
      Data(count: 2),
      Data(count: 3),
      Data(count: 3201),
      Data([1]),
      Data([0, 0, 1]),
      Data([0, 0, 0, 128]),
      Data([1, 0]),
      Data([255, 255]),
      Data(repeating: 0, count: 2050) + Data([0x40]),
    ]
    for data in cases {
      XCTAssertEqual(PCMAnalyzer.hasNonZero(data), data.contains(where: { $0 != 0 }), "\(data)")
    }
    // Unaligned slice (startIndex offset by 1 byte).
    let raw = Data([0xFF, 0x00, 0x00, 0x00, 0x02])
    let zeroSlice = raw[1..<4]
    let nonZeroSlice = raw[1..<5]
    XCTAssertFalse(PCMAnalyzer.hasNonZero(zeroSlice))
    XCTAssertTrue(PCMAnalyzer.hasNonZero(nonZeroSlice))
  }

  func testTapRingBufferWraparoundAndVariableFrameCounts() throws {
    let format = try XCTUnwrap(
      AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
    let ring = try XCTUnwrap(TapRingBuffer(format: format, frameCapacity: 2048, slotCount: 4))
    let sizes: [AVAudioFrameCount] = [1, 17, 320, 513, 1024, 2048, 64, 7, 1500, 3]
    var expected: [(AVAudioFrameCount, Float, TimeInterval)] = []
    var delivered: [(AVAudioFrameCount, Float, TimeInterval)] = []
    var droppedTotal: UInt64 = 0

    for (index, size) in sizes.enumerated() {
      let value = Float(index + 1)
      let ts = TimeInterval(index) * 0.01
      let buffer = try makePCMBuffer(format: format, frameCount: size, fill: value)
      let result = ring.push(buffer: buffer, capturedAt: ts)
      if case .pushed = result {
        expected.append((size, value, ts))
      } else {
        XCTFail("Unexpected push result \(result) at index \(index)")
      }
      if index % 2 == 1 {
        ring.drainAvailable(
          handler: { buf, time in
            delivered.append((buf.frameLength, buf.floatChannelData![0][0], time))
          },
          onDropped: { droppedTotal += $0 })
      }
    }
    ring.drain(
      handler: { buf, time in
        delivered.append((buf.frameLength, buf.floatChannelData![0][0], time))
      },
      onDropped: { droppedTotal += $0 })

    XCTAssertEqual(droppedTotal, 0)
    XCTAssertEqual(delivered.count, expected.count)
    for (got, want) in zip(delivered, expected) {
      XCTAssertEqual(got.0, want.0)
      XCTAssertEqual(got.1, want.1)
      XCTAssertEqual(got.2, want.2)
    }
  }

  func testTapRingBufferOverflowAndFormatMismatch() throws {
    let format = try XCTUnwrap(
      AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
    let stereo = try XCTUnwrap(
      AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 2, interleaved: false))
    let ring = try XCTUnwrap(TapRingBuffer(format: format, frameCapacity: 512, slotCount: 4))

    for i in 1...4 {
      let buf = try makePCMBuffer(format: format, frameCount: 64, fill: Float(i))
      guard case .pushed = ring.push(buffer: buf, capturedAt: TimeInterval(i)) else {
        return XCTFail("Expected slot \(i) to push")
      }
    }
    // Overflow.
    let overflowBuf = try makePCMBuffer(format: format, frameCount: 64, fill: 99)
    guard case .dropped = ring.push(buffer: overflowBuf, capturedAt: 5) else {
      return XCTFail("Expected overflow drop")
    }
    // Oversize buffer.
    let oversizeBuf = try makePCMBuffer(format: format, frameCount: 600, fill: 100)
    guard case .dropped = ring.push(buffer: oversizeBuf, capturedAt: 6) else {
      return XCTFail("Expected oversize drop")
    }
    // Format/channel mismatch.
    let mismatchBuf = try makePCMBuffer(format: stereo, frameCount: 64, fill: 101)
    guard case .dropped = ring.push(buffer: mismatchBuf, capturedAt: 7) else {
      return XCTFail("Expected format mismatch drop")
    }

    var values: [Float] = []
    var dropped: UInt64 = 0
    ring.drain(
      handler: { buf, _ in values.append(buf.floatChannelData![0][0]) },
      onDropped: { dropped += $0 })
    XCTAssertEqual(values, [1, 2, 3, 4])
    XCTAssertEqual(dropped, 3)
  }

  func testTapRingBufferCloseStopsNewWritesAndPreservesPreCloseDrain() throws {
    let format = try XCTUnwrap(
      AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
    let ring = try XCTUnwrap(TapRingBuffer(format: format, frameCapacity: 256, slotCount: 4))
    let first = try makePCMBuffer(format: format, frameCount: 32, fill: 11)
    let second = try makePCMBuffer(format: format, frameCount: 32, fill: 22)
    guard case .pushed = ring.push(buffer: first, capturedAt: 1),
      case .pushed = ring.push(buffer: second, capturedAt: 2)
    else { return XCTFail("Expected pre-close pushes to succeed") }

    ring.close()
    let third = try makePCMBuffer(format: format, frameCount: 32, fill: 33)
    XCTAssertEqual(ring.push(buffer: third, capturedAt: 3), .closed)

    var values: [Float] = []
    ring.drainAvailable(
      handler: { buf, _ in values.append(buf.floatChannelData![0][0]) }, onDropped: { _ in })
    XCTAssertEqual(values, [11, 22])
  }

  func testTapRingBufferConcurrentProducerConsumer() throws {
    let format = try XCTUnwrap(
      AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
    let ring = try XCTUnwrap(TapRingBuffer(format: format, frameCapacity: 256, slotCount: 8))
    let total = 400
    let producer = DispatchQueue(label: "tok.tests.ring.producer")
    let consumer = DispatchQueue(label: "tok.tests.ring.consumer")
    let done = expectation(description: "Producer and consumer complete")

    var accepted = 0
    var received: [Int] = []
    var producerDropped = 0
    var consumerDropped: UInt64 = 0
    let stateLock = NSLock()

    var fulfilled = false
    let finishIfReady: () -> Void = {
      stateLock.lock()
      let shouldFulfill =
        !fulfilled
        && (received.count + Int(consumerDropped)) == total
        && producerDropped == Int(consumerDropped)
      if shouldFulfill { fulfilled = true }
      stateLock.unlock()
      if shouldFulfill { done.fulfill() }
    }

    producer.async {
      for i in 1...total {
        guard let buf = try? self.makePCMBuffer(format: format, frameCount: 32, fill: Float(i))
        else { continue }
        let res = ring.push(buffer: buf, capturedAt: TimeInterval(i))
        var shouldWake = false
        switch res {
        case .pushed(let wake):
          stateLock.lock()
          accepted += 1
          stateLock.unlock()
          shouldWake = wake
        case .dropped(let wake):
          stateLock.lock()
          producerDropped += 1
          stateLock.unlock()
          shouldWake = wake
        case .closed:
          break
        }
        if shouldWake {
          consumer.async {
            ring.drain(
              handler: { buf, _ in
                let v = Int(buf.floatChannelData![0][0])
                stateLock.lock()
                received.append(v)
                stateLock.unlock()
              },
              onDropped: { count in
                stateLock.lock()
                consumerDropped += count
                stateLock.unlock()
              })
            finishIfReady()
          }
        }
        if i % 16 == 0 { usleep(100) }
      }
      finishIfReady()
    }

    wait(for: [done], timeout: 5)
    XCTAssertEqual(received.count, accepted)
    XCTAssertEqual(received, received.sorted())
    XCTAssertEqual(Int(consumerDropped), producerDropped)
  }

  func testTapRingBufferWakeSourceDrainsReliablyAcrossRepeatedBursts() throws {
    let format = try XCTUnwrap(
      AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
    let ring = try XCTUnwrap(TapRingBuffer(format: format, frameCapacity: 256, slotCount: 8))
    let consumer = DispatchQueue(label: "tok.tests.ring.wakesource.consumer")
    let producer = DispatchQueue(label: "tok.tests.ring.wakesource.producer")
    let wakeSource = DispatchSource.makeUserDataOrSource(queue: consumer)
    defer { wakeSource.cancel() }

    let total = 500
    let done = expectation(description: "Wake source drained all items without missed wakeups")
    let stateLock = NSLock()
    var accepted = 0
    var producerDropped = 0
    var received: [Int] = []
    var consumerDropped: UInt64 = 0
    var fulfilled = false

    let finishIfReady: () -> Void = {
      stateLock.lock()
      let shouldFulfill =
        !fulfilled
        && accepted + producerDropped == total
        && received.count + Int(consumerDropped) == total
      if shouldFulfill { fulfilled = true }
      stateLock.unlock()
      if shouldFulfill { done.fulfill() }
    }

    wakeSource.setEventHandler {
      ring.drain(
        handler: { buf, _ in
          let value = Int(buf.floatChannelData![0][0])
          stateLock.lock()
          received.append(value)
          stateLock.unlock()
        },
        onDropped: { count in
          stateLock.lock()
          consumerDropped += count
          stateLock.unlock()
        })
      finishIfReady()
    }
    wakeSource.resume()

    let buffers = try (1...total).map {
      try makePCMBuffer(format: format, frameCount: 16, fill: Float($0))
    }

    producer.async {
      for (index, buffer) in buffers.enumerated() {
        switch ring.push(buffer: buffer, capturedAt: TimeInterval(index)) {
        case .pushed(let shouldWake):
          stateLock.lock()
          accepted += 1
          stateLock.unlock()
          if shouldWake { wakeSource.or(data: 1) }
        case .dropped(let shouldWake):
          stateLock.lock()
          producerDropped += 1
          stateLock.unlock()
          if shouldWake { wakeSource.or(data: 1) }
        case .closed:
          break
        }
        // Vary cadence across idle and busy windows to stress the wakeup handshake.
        if index % 7 == 0 { usleep(100) } else if index % 3 == 0 { sched_yield() }
      }
      finishIfReady()
    }

    wait(for: [done], timeout: 5)
    XCTAssertEqual(received.count, accepted)
    XCTAssertEqual(received, received.sorted())
    XCTAssertEqual(Int(consumerDropped), producerDropped)
  }

  func testBuffersCapturedBeforeRecordingStartTimeAreDroppedWithZeroPreRoll() {
    let capture = AudioCaptureEngine(preRollMs: 0, chunkMs: 20, silenceFlushMs: 0)
    capture.lifecycle = MicrophoneLifecycle(
      rebuild: { true }, stop: {}, running: { true }, interrupted: { _ in })
    capture.lifecycle.start()
    capture.lifecycle.queue.sync {
      capture.lifecycle.receivedBufferOnQueue(
        generation: capture.lifecycle.generation, at: ProcessInfo.processInfo.systemUptime)
    }

    var streamed: [Data] = []
    capture.onAudioChunk = { streamed.append($0) }

    // Block audioProcessingQueue to simulate a buffer captured before key-down that arrives late.
    let gate = DispatchSemaphore(value: 0)
    let entered = expectation(description: "processing queue blocked")
    capture.audioProcessingQueue.async {
      entered.fulfill()
      _ = gate.wait(timeout: .now() + 2)
    }
    wait(for: [entered], timeout: 1)

    let capturedBeforeStart = ProcessInfo.processInfo.systemUptime
    usleep(2000)
    XCTAssertTrue(capture.startRecording())
    let stale = [Int16](repeating: 12_000, count: 320)
    capture.audioProcessingQueue.async {
      stale.withUnsafeBufferPointer { capture.receive($0, capturedAt: capturedBeforeStart) }
    }
    gate.signal()
    capture.audioProcessingQueue.sync {}

    let emptyResult = capture.stopRecording(
      gracePeriodMs: 0, minTrailMs: 0, maxTrailMs: 0, silenceThresholdDb: -40)
    XCTAssertEqual(emptyResult.pcmData.count, 0)
    XCTAssertEqual(emptyResult.capturedBytes, 0)
    XCTAssertEqual(emptyResult.speechFrames, 0)
    XCTAssertTrue(streamed.isEmpty)

    // Post-key-down samples (>= recordingStartTime) are recorded and streamed normally.
    capture.audioProcessingQueue.sync {
      capture.startRecordingOnQueue()
      let start = capture.recordingStartTime
      let atStart = [Int16](repeating: 6_000, count: 320)
      let afterStart = [Int16](repeating: 7_000, count: 320)
      stale.withUnsafeBufferPointer { capture.receive($0, capturedAt: start - 0.01) }
      atStart.withUnsafeBufferPointer { capture.receive($0, capturedAt: start) }
      afterStart.withUnsafeBufferPointer { capture.receive($0, capturedAt: start + 0.02) }
    }
    let result = capture.stopRecording(
      gracePeriodMs: 0, minTrailMs: 0, maxTrailMs: 0, silenceThresholdDb: -40)
    let expectedAtStart = [Int16](repeating: 6_000, count: 320).withUnsafeBytes { Data($0) }
    let expectedAfterStart = [Int16](repeating: 7_000, count: 320).withUnsafeBytes { Data($0) }
    XCTAssertEqual(result.capturedBytes, 1280)
    XCTAssertEqual(result.speechFrames, 2)
    XCTAssertEqual(streamed, [expectedAtStart, expectedAfterStart])
  }

  func testPreRollWindowAcceptsInFlightBufferWithinConfiguredPreRollAndDropsOlder() {
    let capture = AudioCaptureEngine(preRollMs: 200, chunkMs: 20, silenceFlushMs: 0)
    var streamed: [Data] = []
    capture.onAudioChunk = { streamed.append($0) }

    let tooOld = [Int16](repeating: 12_000, count: 320)
    let insidePreRoll = [Int16](repeating: 5_000, count: 320)
    let afterStart = [Int16](repeating: 7_000, count: 320)
    capture.audioProcessingQueue.sync {
      capture.startRecordingOnQueue()
      let start = capture.recordingStartTime
      tooOld.withUnsafeBufferPointer { capture.receive($0, capturedAt: start - 0.25) }
      insidePreRoll.withUnsafeBufferPointer { capture.receive($0, capturedAt: start - 0.05) }
      afterStart.withUnsafeBufferPointer { capture.receive($0, capturedAt: start + 0.02) }
    }

    let result = capture.stopRecording(
      gracePeriodMs: 0, minTrailMs: 0, maxTrailMs: 0, silenceThresholdDb: -40)
    let expectedPreRoll = insidePreRoll.withUnsafeBytes { Data($0) }
    let expectedAfter = afterStart.withUnsafeBytes { Data($0) }
    XCTAssertEqual(result.capturedBytes, 1280)
    XCTAssertEqual(result.speechFrames, 2)
    XCTAssertEqual(streamed, [expectedPreRoll, expectedAfter])
  }

  func testChunkDataIndependenceAcrossMultipleFlushes() {
    // 20 ms chunks (640 bytes = 320 samples).
    let capture = AudioCaptureEngine(preRollMs: 0, chunkMs: 20, silenceFlushMs: 0)
    var chunks: [Data] = []
    capture.onAudioChunk = { chunks.append($0) }
    capture.audioProcessingQueue.sync {
      capture.startRecordingOnQueue()
      for id in Int16(1)...Int16(4) {
        let samples = [Int16](repeating: id * 1000, count: 320)
        samples.withUnsafeBufferPointer { capture.receive($0) }
      }
    }
    XCTAssertEqual(chunks.count, 4)
    for (index, chunk) in chunks.enumerated() {
      let expected = [Int16](repeating: Int16(index + 1) * 1000, count: 320).withUnsafeBytes {
        Data($0)
      }
      XCTAssertEqual(chunk, expected, "chunk \(index) must not be mutated by later chunks")
    }
  }

  func testOnAudioChunkLevelsContract() {
    let capture = AudioCaptureEngine(preRollMs: 0, chunkMs: 40, silenceFlushMs: 20)
    var legacyCalls = 0
    var levelChunks: [(Data, [Double])] = []
    capture.onAudioChunk = { _ in legacyCalls += 1 }
    capture.onAudioChunkLevels = { data, levels in levelChunks.append((data, levels)) }

    capture.audioProcessingQueue.sync {
      capture.startRecordingOnQueue()
      // 640 samples = 2 frames of 20 ms -> 1 chunk of 40 ms with 2 frame levels.
      let loud = [Int16](repeating: 8000, count: 640)
      loud.withUnsafeBufferPointer { capture.receive($0) }
    }
    let result = capture.stopRecording(
      gracePeriodMs: 0, minTrailMs: 0, maxTrailMs: 0, silenceThresholdDb: -40)
    XCTAssertFalse(result.interrupted)
    XCTAssertEqual(legacyCalls, 0, "onAudioChunk must not be called when onAudioChunkLevels is set")
    XCTAssertEqual(levelChunks.count, 2, "one real chunk + one synthetic silence flush")
    XCTAssertEqual(levelChunks[0].1.count, 2)
    XCTAssertGreaterThan(levelChunks[0].1[0], -20)
    XCTAssertEqual(levelChunks[1].0, Data(count: 640))
    XCTAssertTrue(levelChunks[1].1.isEmpty, "synthetic silence must carry empty levels")
  }

  func testZeroOnReleasePrivacyAndReuse() {
    // 1. Direct RecordingBox wipe & reuse.
    var box: RecordingBox? = RecordingBox(capacity: 128)
    let rawPtr = box!.ptr
    let secret = Data([1, 2, 3, 4, 5, 6, 7, 8])
    secret.withUnsafeBytes { box!.append($0) }
    XCTAssertTrue(isKnownUniquelyReferenced(&box))
    box!.zeroAndReset()
    XCTAssertEqual(box!.count, 0)
    for i in 0..<8 {
      XCTAssertEqual(rawPtr.load(fromByteOffset: i, as: UInt8.self), 0, "byte \(i) must be zeroed")
    }
    let next = Data(repeating: 0x2A, count: 64)
    next.withUnsafeBytes { box!.append($0) }
    XCTAssertEqual(box!.ptr, rawPtr, "backing storage should be reused after zeroAndReset")

    // 2. Shared Data keeps box alive and prevents premature zeroing.
    let shared: Data? = box!.makeSharedData()
    XCTAssertFalse(isKnownUniquelyReferenced(&box))
    XCTAssertEqual(shared, next)
    box = nil
    XCTAssertEqual(shared, next)

    // 3. Engine releaseRecordedAudio() drops shared reference without corrupting caller's Data.
    let capture = AudioCaptureEngine(preRollMs: 0, silenceFlushMs: 0)
    capture.audioProcessingQueue.sync {
      capture.startRecordingOnQueue()
      let samples = [Int16](repeating: 4000, count: 320)
      samples.withUnsafeBufferPointer { capture.receive($0) }
    }
    let captured = capture.stopRecording(
      gracePeriodMs: 0, minTrailMs: 0, maxTrailMs: 0, silenceThresholdDb: -40)
    let expected = captured.pcmData
    capture.releaseRecordedAudio()
    XCTAssertTrue(capture.recordedPCMData.isEmpty)
    XCTAssertEqual(captured.pcmData, expected, "caller's CapturedAudio.pcmData must stay intact")

    // 4. Static recycleRecording zeroes unshared storage, drops shared without copying.
    let limit = AudioCaptureEngine.maxRetainedRecordingBytes
    var small = Data(repeating: 0x5A, count: 1024)
    XCTAssertFalse(AudioCaptureEngine.recycleRecording(&small))
    XCTAssertTrue(small.isEmpty)
    var large = Data(repeating: 0x5A, count: limit + 1)
    XCTAssertTrue(AudioCaptureEngine.recycleRecording(&large))
    XCTAssertTrue(large.isEmpty)
    var sharedBuf = Data(repeating: 0x33, count: 64)
    let alias = sharedBuf
    XCTAssertTrue(AudioCaptureEngine.recycleRecording(&sharedBuf, shared: true))
    XCTAssertTrue(sharedBuf.isEmpty)
    XCTAssertEqual(alias, Data(repeating: 0x33, count: 64))
  }

  func testStartRecordingDoesNotBlockOnAudioProcessingQueue() {
    let capture = AudioCaptureEngine(preRollMs: 10, chunkMs: 100, silenceFlushMs: 0)
    var delivered = Data()
    capture.onAudioChunk = { delivered.append($0) }
    capture.lifecycle = MicrophoneLifecycle(
      rebuild: { true }, stop: {}, running: { true }, interrupted: { _ in })
    capture.lifecycle.start()
    capture.lifecycle.queue.sync {
      capture.lifecycle.receivedBufferOnQueue(
        generation: capture.lifecycle.generation, at: ProcessInfo.processInfo.systemUptime)
    }
    XCTAssertTrue(capture.isEngineRunning)

    let preRoll = (1...160).map { Int16($0) }
    capture.audioProcessingQueue.sync {
      preRoll.withUnsafeBufferPointer { capture.receive($0) }
    }

    // Hold audioProcessingQueue while calling startRecording() on main.
    let gate = DispatchSemaphore(value: 0)
    let entered = expectation(description: "processing queue blocked")
    capture.audioProcessingQueue.async {
      entered.fulfill()
      _ = gate.wait(timeout: .now() + 2)
    }
    wait(for: [entered], timeout: 1)

    let started = capture.startRecording()
    XCTAssertTrue(started)
    XCTAssertEqual(
      capture.preRollMsUsedInTurn, 10, "preRollMsUsedInTurn must be accurate right away")

    gate.signal()
    let live = (161...320).map { Int16($0) }
    capture.audioProcessingQueue.sync {
      live.withUnsafeBufferPointer { capture.receive($0) }
    }
    _ = capture.stopRecording(
      gracePeriodMs: 0, minTrailMs: 0, maxTrailMs: 0, silenceThresholdDb: -40)
    let expected = (preRoll + live).withUnsafeBytes { Data($0) }
    XCTAssertEqual(delivered, expected, "pre-roll must precede live audio in exact order")
  }

  func testAudioDuckerAsyncOrderingAndRestoreAndWait() {
    var volume: Float32 = 1.0
    var writes: [(Float32, Bool)] = []
    let stateLock = NSLock()
    let gate = DispatchSemaphore(value: 0)
    let firstRead = expectation(description: "first HAL read off main")
    var readOnce = false

    let hal = AudioDucker.HAL(
      defaultOutputDevice: {
        stateLock.lock()
        let block = !readOnce
        readOnce = true
        stateLock.unlock()
        if block {
          XCTAssertFalse(Thread.isMainThread)
          firstRead.fulfill()
          _ = gate.wait(timeout: .now() + 2)
        }
        return 42
      },
      volumeElements: { _ in [0] },
      readVolume: { _, _ in
        stateLock.lock()
        defer { stateLock.unlock() }
        return volume
      },
      writeVolume: { _, _, value in
        stateLock.lock()
        volume = value
        writes.append((value, Thread.isMainThread))
        stateLock.unlock()
        return true
      })
    let ducker = AudioDucker(hal: hal)
    ducker.duck(toFraction: 0.25)
    wait(for: [firstRead], timeout: 1)
    // restore() cancels/follows the in-flight duck without blocking main.
    ducker.restore()
    gate.signal()
    XCTAssertTrue(ducker.restoreAndWait(timeout: 1))
    XCTAssertFalse(ducker.isDucked)
    XCTAssertEqual(volume, 1.0, accuracy: 0.001)
    XCTAssertTrue(writes.allSatisfy { !$0.1 }, "HAL writes must stay off main")

    // Queued duck superseded by restore() before execution performs zero volume dip.
    stateLock.lock()
    writes.removeAll()
    stateLock.unlock()
    ducker.duck(toFraction: 0.25)
    ducker.restore()
    XCTAssertTrue(ducker.restoreAndWait(timeout: 1))
    XCTAssertEqual(volume, 1.0, accuracy: 0.001)
    XCTAssertFalse(ducker.isDucked)
  }

  func testReleasedRecordingKeepsItsStorageUnlessSomeoneStillReadsIt() {
    let capture = AudioCaptureEngine(preRollMs: 0)
    capture.setRecordedPCMLocked(Data(repeating: 7, count: 4096))
    weak var kept = capture.recordingBox
    capture.releaseRecordedAudio()
    XCTAssertNotNil(kept, "an unshared recording is wiped and reused")
    XCTAssertEqual(kept?.count, 0)

    capture.setRecordedPCMLocked(Data(repeating: 9, count: 4096))
    weak var shared = capture.recordingBox
    var reader: Data? = capture.recordedPCMData
    capture.releaseRecordedAudio()
    XCTAssertNil(capture.recordingBox, "a shared recording is let go, not wiped under its reader")
    XCTAssertEqual(reader, Data(repeating: 9, count: 4096))
    reader = nil
    XCTAssertNil(shared)
  }

  func testTapRingBufferRejectsAChangedFormatWithTheSameLayout() throws {
    func format(_ common: AVAudioCommonFormat, _ rate: Double) throws -> AVAudioFormat {
      try XCTUnwrap(
        AVAudioFormat(commonFormat: common, sampleRate: rate, channels: 1, interleaved: false))
    }
    let expected = try format(.pcmFormatFloat32, 48_000)
    let ring = try XCTUnwrap(TapRingBuffer(format: expected, frameCapacity: 512, slotCount: 4))
    let same = try makePCMBuffer(
      format: format(.pcmFormatFloat32, 48_000), frameCount: 64, fill: 0.5)
    XCTAssertEqual(ring.push(buffer: same, capturedAt: 1), .pushed(shouldWake: true))
    // One channel, one buffer and few enough bytes: only the format tells these apart.
    for changed in [
      try format(.pcmFormatFloat32, 16_000), try format(.pcmFormatInt32, 48_000),
      try format(.pcmFormatInt16, 48_000),
    ] {
      let buffer = try makePCMBuffer(format: changed, frameCount: 64, fill: 0.9)
      XCTAssertEqual(
        ring.push(buffer: buffer, capturedAt: 2), .dropped(shouldWake: false), "\(changed)")
    }
    var (values, dropped): ([Float], UInt64) = ([], 0)
    ring.drain(
      handler: { buffer, _ in values.append(buffer.floatChannelData![0][0]) },
      onDropped: { dropped += $0 })
    XCTAssertEqual(values, [0.5])
    XCTAssertEqual(dropped, 3)
  }

  /// A started recording whose 400 ms pre-roll is queued behind a blocked processing queue.
  private func captureWithQueuedPreRoll() -> (AudioCaptureEngine, release: () -> Void) {
    let capture = AudioCaptureEngine(preRollMs: 400, chunkMs: 100, silenceFlushMs: 0)
    capture.lifecycle = MicrophoneLifecycle(
      rebuild: { true }, stop: {}, running: { true }, interrupted: { _ in })
    capture.lifecycle.start()
    capture.lifecycle.queue.sync {
      capture.lifecycle.receivedBufferOnQueue(
        generation: capture.lifecycle.generation, at: ProcessInfo.processInfo.systemUptime)
    }
    let preRoll = [Int16](repeating: 1000, count: 6400)
    capture.audioProcessingQueue.sync { preRoll.withUnsafeBufferPointer { capture.receive($0) } }
    capture.audioProcessingQueue.suspend()
    XCTAssertTrue(capture.startRecording())
    return (
      capture,
      {
        capture.audioProcessingQueue.resume()
        capture.audioProcessingQueue.sync {}
      }
    )
  }

  func testPreRollStreamsWhenNothingInterruptsIt() {
    let (capture, release) = captureWithQueuedPreRoll()
    var chunks = 0
    capture.onAudioChunkLevels = { _, _ in chunks += 1 }
    release()
    XCTAssertEqual(chunks, 4)
  }

  func testPreRollNeverStreamsAfterTheTurnEndedOrWasInterrupted() {
    let endings: [(String, (AudioCaptureEngine) -> Void)] = [
      ("interrupted", { $0.discardFailedBuffer() }),
      ("stopped", { capture in capture.lock.withLock { capture.isRecording = false } }),
    ]
    for (name, end) in endings {
      let (capture, release) = captureWithQueuedPreRoll()
      var chunks = 0
      capture.onAudioChunkLevels = { _, _ in chunks += 1 }
      end(capture)
      release()
      XCTAssertEqual(chunks, 0, name)
    }
  }

  func testAnInterruptionBetweenPreRollChunksStopsTheRest() {
    let (capture, release) = captureWithQueuedPreRoll()
    var chunks = 0
    capture.onAudioChunkLevels = { [unowned capture] _, _ in
      chunks += 1
      if chunks == 2 { capture.discardFailedBuffer() }
    }
    release()
    XCTAssertEqual(chunks, 2)
  }

  func testANewTurnSupersedesPreRollStillQueuedForTheLastOne() {
    let (capture, release) = captureWithQueuedPreRoll()
    var chunks = 0
    capture.onAudioChunkLevels = { _, _ in chunks += 1 }
    capture.startRecordingOnQueue()
    release()
    XCTAssertEqual(chunks, 0, "the new turn has no pre-roll, and the old turn's is stale")
  }

  /// An output that rounds every level to one of `steps`. With `lateReads`, a read returns the
  /// level before the latest write once, as a driver that applies writes asynchronously does.
  private final class SteppedOutput: @unchecked Sendable {
    private let lock = NSLock()
    private let steps: Float32
    private let lateReads: Bool
    private var (level, stale): (Float32, Float32?)
    init(steps: Float32, level: Float32, lateReads: Bool = false) {
      (self.steps, self.lateReads) = (steps, lateReads)
      (self.level, stale) = ((level * steps).rounded() / steps, nil)
    }
    var volume: Float32 {
      get { lock.withLock { level } }
      set {
        lock.withLock {
          stale = lateReads ? level : nil
          level = (newValue * steps).rounded() / steps
        }
      }
    }
    func setSettledVolume(_ newValue: Float32) {
      lock.withLock {
        stale = nil
        level = (newValue * steps).rounded() / steps
      }
    }
    var hal: AudioDucker.HAL {
      AudioDucker.HAL(
        defaultOutputDevice: { 42 }, volumeElements: { _ in [0] },
        readVolume: { [self] _, _ in
          lock.withLock {
            defer { stale = nil }
            return stale ?? level
          }
        },
        writeVolume: { [self] _, _, value in
          volume = value
          return true
        })
    }
  }

  @discardableResult
  private func waitUntil(
    timeout: TimeInterval = 2.0,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ condition: () -> Bool
  ) -> Bool {
    let deadline = ProcessInfo.processInfo.systemUptime + timeout
    while !condition() {
      if ProcessInfo.processInfo.systemUptime >= deadline {
        XCTFail("Timed out waiting for condition after \(timeout)s", file: file, line: line)
        return false
      }
      usleep(200)
    }
    return true
  }

  func testDuckingRestoresOutputsWithSteppedVolume() {
    for lateReads in [false, true] {
      for steps: Float32 in [16, 32, 64] {
        for start: Float32 in [0.9, 0.8, 0.55, 0.3] {
          let output = SteppedOutput(steps: steps, level: start, lateReads: lateReads)
          let original = output.volume
          let ducker = AudioDucker(hal: output.hal, confirmationDelay: 0.001)
          ducker.duck(toFraction: 0.27)
          let label = "steps=\(steps) start=\(start) late=\(lateReads)"
          guard waitUntil({ ducker.isDucked }) else { return }
          XCTAssertLessThan(output.volume, original, label)
          XCTAssertTrue(ducker.restoreAndWait(timeout: 1), label)
          XCTAssertEqual(output.volume, original, accuracy: 0.0001, label)
        }
      }
    }
  }

  func testAVolumeChangeDuringTheTurnIsKept() {
    let output = SteppedOutput(steps: 64, level: 0.75)
    let ducker = AudioDucker(hal: output.hal)
    ducker.duck(toFraction: 0.27)
    guard waitUntil({ ducker.isDucked }) else { return }
    let changed = output.volume + 1 / 64
    output.volume = changed
    XCTAssertTrue(ducker.restoreAndWait(timeout: 1))
    XCTAssertEqual(output.volume, changed, "one step of a 64-step output is the user's choice")
  }

  func testAVolumeChangeDuringTheTurnIsKeptOnLateReadSteppedOutput() {
    let output = SteppedOutput(steps: 16, level: 0.55, lateReads: true)
    let ducker = AudioDucker(hal: output.hal, confirmationDelay: 0.001)
    ducker.duck(toFraction: 0.27)
    guard waitUntil({ ducker.isDucked }) else { return }
    let changed = output.volume + 1 / 16
    output.setSettledVolume(changed)
    XCTAssertTrue(ducker.restoreAndWait(timeout: 1))
    XCTAssertEqual(output.volume, changed, accuracy: 0.0001)
  }

  func testRestoreDuringConfirmationWaitStillRestoresLateSteppedOutput() {
    let output = SteppedOutput(steps: 16, level: 0.55, lateReads: true)
    let original = output.volume
    let stateLock = NSLock()
    var readCount = 0
    let confirmEntered = expectation(description: "confirmation re-read started")
    let gate = DispatchSemaphore(value: 0)
    let baseHAL = output.hal
    let hal = AudioDucker.HAL(
      defaultOutputDevice: baseHAL.defaultOutputDevice,
      volumeElements: baseHAL.volumeElements,
      readVolume: { device, element in
        stateLock.lock()
        readCount += 1
        let count = readCount
        stateLock.unlock()
        if count == 3 {
          // 1: initial read, 2: stale immediate read-back, 3: confirmation re-read.
          confirmEntered.fulfill()
          _ = gate.wait(timeout: .now() + 2)
        }
        return baseHAL.readVolume(device, element)
      },
      writeVolume: baseHAL.writeVolume)

    let ducker = AudioDucker(hal: hal, confirmationDelay: 0.001)
    ducker.duck(toFraction: 0.27)
    wait(for: [confirmEntered], timeout: 2)
    ducker.restore()
    gate.signal()
    XCTAssertTrue(ducker.restoreAndWait(timeout: 2))
    XCTAssertFalse(ducker.isDucked)
    XCTAssertEqual(output.volume, original, accuracy: 0.0001)
  }
}
