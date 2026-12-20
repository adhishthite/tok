// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AVFoundation
import AudioToolbox
import Foundation
import Synchronization

extension FixedWidthInteger {
  var littleEndianBytes: [UInt8] { withUnsafeBytes(of: self.littleEndian) { Array($0) } }
}

enum WAVEncoder {
  static func encode(from pcm16Data: Data, sampleRate: Int = 16000, channels: Int = 1) -> Data {
    var wav = Data(capacity: 44 + pcm16Data.count)
    func append<T: FixedWidthInteger>(_ value: T) {
      withUnsafeBytes(of: value.littleEndian) { wav.append(contentsOf: $0) }
    }
    wav.append(contentsOf: "RIFF".utf8)
    append(UInt32(36 + pcm16Data.count))
    wav.append(contentsOf: "WAVEfmt ".utf8)
    append(UInt32(16))
    append(UInt16(1))
    append(UInt16(channels))
    append(UInt32(sampleRate))
    append(UInt32(sampleRate * channels * 2))
    append(UInt16(channels * 2))
    append(UInt16(16))
    wav.append(contentsOf: "data".utf8)
    append(UInt32(pcm16Data.count))
    wav.append(pcm16Data)
    return wav
  }
}

/// Encodes 16 kHz Int16 mono PCM in memory for REST fallback: lossless FLAC when smaller than
/// WAV, otherwise WAV (the upper bound `GeminiRestClient` sizes turns against).
enum RestAudioEncoder {
  static let sampleRate = 16_000.0
  static func encode(
    pcm: Data, flacEncoder: (Data) throws -> Data = { try RestAudioEncoder.flac(pcm: $0) }
  ) -> (data: Data, mimeType: String) {
    do {
      let encoded = try flacEncoder(pcm)
      if encoded.count < pcm.count + 44 { return (encoded, "audio/flac") }
    } catch {
      if !reported.exchange(true, ordering: .relaxed) {
        Log.warn(
          "REST", "FLAC encode failed (\(error)); sending WAV. Later failures are not logged.")
      }
    }
    return (WAVEncoder.encode(from: pcm), "audio/wav")
  }
  private static let reported = Atomic<Bool>(false)
  /// Writes a FLAC file into memory via `AVAudioConverter` and `AudioFile` callbacks.
  static func flac(pcm: Data) throws -> Data {
    var description = AudioStreamBasicDescription(
      mSampleRate: sampleRate, mFormatID: kAudioFormatFLAC,
      mFormatFlags: kAppleLosslessFormatFlag_16BitSourceData, mBytesPerPacket: 0,
      mFramesPerPacket: 0, mBytesPerFrame: 0, mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0
    )
    var descriptionSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
    try check(
      AudioFormatGetProperty(
        kAudioFormatProperty_FormatInfo, 0, nil, &descriptionSize, &description), "format info")
    guard
      let pcmFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: true),
      let flacFormat = AVAudioFormat(streamDescription: &description),
      let converter = AVAudioConverter(from: pcmFormat, to: flacFormat),
      let input = AVAudioPCMBuffer(
        pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(pcm.count / 2)),
      let samples = input.int16ChannelData
    else { throw encoderError("setup", kAudioFileUnspecifiedError) }
    input.frameLength = input.frameCapacity
    let bytes = UnsafeMutableRawBufferPointer(start: samples[0], count: Int(input.frameLength) * 2)
    pcm.copyBytes(to: bytes)
    let buffer = NSMutableData()
    // AudioFile holds `buffer` unretained; keep it alive until after AudioFileClose returns.
    defer { withExtendedLifetime(buffer) {} }
    var fileID: AudioFileID?
    try check(
      AudioFileInitializeWithCallbacks(
        Unmanaged.passUnretained(buffer).toOpaque(), readCallback, writeCallback, sizeCallback,
        setSizeCallback, kAudioFileFLACType, &description, [], &fileID), "open")
    guard let fileID else { throw encoderError("open", kAudioFileUnspecifiedError) }
    var closed = false
    defer { if !closed { AudioFileClose(fileID) } }
    let output = AVAudioCompressedBuffer(
      format: flacFormat, packetCapacity: 16, maximumPacketSize: converter.maximumOutputPacketSize)
    var supplied = false
    var cookieWritten = false
    var packetIndex: Int64 = 0
    while true {
      var conversionError: NSError?
      let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
        if supplied || input.frameLength == 0 {
          inputStatus.pointee = .endOfStream
          return nil
        }
        supplied = true
        inputStatus.pointee = .haveData
        return input
      }
      if status == .error {
        throw conversionError ?? encoderError("convert", kAudioFileUnspecifiedError)
      }
      if !cookieWritten {
        try writeStreamInfo(converter, to: fileID)
        cookieWritten = true
      }
      if output.packetCount > 0 {
        var packets = UInt32(output.packetCount)
        try check(
          AudioFileWritePackets(
            fileID, false, output.byteLength, output.packetDescriptions, packetIndex, &packets,
            output.data), "write")
        packetIndex += Int64(packets)
      }
      if status == .endOfStream { break }
    }
    // Rewrite stream info with final sample count/frame sizes and trim trailing packet padding.
    try writeStreamInfo(converter, to: fileID)
    let framesPerPacket = Int64(description.mFramesPerPacket)
    let validFrames = Int64(input.frameLength)
    var table = AudioFilePacketTableInfo(
      mNumberValidFrames: validFrames, mPrimingFrames: 0,
      mRemainderFrames: Int32(max(0, packetIndex * framesPerPacket - validFrames)))
    try check(
      AudioFileSetProperty(
        fileID, kAudioFilePropertyPacketTableInfo,
        UInt32(MemoryLayout<AudioFilePacketTableInfo>.size), &table), "packet table")
    closed = true
    try check(AudioFileClose(fileID), "finish")
    return buffer as Data
  }
  private static func writeStreamInfo(_ converter: AVAudioConverter, to fileID: AudioFileID) throws
  {
    guard let cookie = converter.magicCookie else { return }
    try cookie.withUnsafeBytes { raw in
      guard let base = raw.baseAddress else { return }
      try check(
        AudioFileSetProperty(fileID, kAudioFilePropertyMagicCookieData, UInt32(raw.count), base),
        "stream info")
    }
  }
  private static func check(_ status: OSStatus, _ step: String) throws {
    if status != noErr { throw encoderError(step, status) }
  }
  private static func encoderError(_ step: String, _ status: OSStatus) -> NSError {
    NSError(
      domain: "Tok.RestAudioEncoder", code: Int(status),
      userInfo: [NSLocalizedDescriptionKey: "FLAC \(step) failed (\(status))"])
  }
  private static func data(_ context: UnsafeMutableRawPointer) -> NSMutableData {
    Unmanaged<NSMutableData>.fromOpaque(context).takeUnretainedValue()
  }
  private static let readCallback: AudioFile_ReadProc = { context, position, count, out, actual in
    let buffer = data(context)
    let start = min(Int(position), buffer.length)
    let length = min(Int(count), buffer.length - start)
    if length > 0 { memcpy(out, buffer.bytes + start, length) }
    actual.pointee = UInt32(max(0, length))
    return noErr
  }
  private static let writeCallback: AudioFile_WriteProc = {
    context, position, count, input, actual in
    let buffer = data(context)
    let end = Int(position) + Int(count)
    if end > buffer.length { buffer.length = end }
    buffer.replaceBytes(in: NSRange(location: Int(position), length: Int(count)), withBytes: input)
    actual.pointee = count
    return noErr
  }
  private static let sizeCallback: AudioFile_GetSizeProc = { context in Int64(data(context).length)
  }
  private static let setSizeCallback: AudioFile_SetSizeProc = { context, size in
    data(context).length = Int(size)
    return noErr
  }
}
