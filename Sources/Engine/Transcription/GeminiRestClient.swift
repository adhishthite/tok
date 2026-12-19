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

struct GeminiRestClient {
  /// The documented ceiling for an inline generateContent request body is 20 MB. Audio is
  /// wrapped in base64, which adds a third. Fail before the upload instead of after a 400
  /// that costs the whole round trip.
  static let maxInlineAudioBytes = 20 * 1024 * 1024

  /// Seconds of 16 kHz 16-bit mono audio that fit under maxInlineAudioBytes as WAV once the
  /// header and base64 expansion are counted: about 491 s. The engine caps every turn here.
  /// RestAudioEncoder never returns more than the WAV size, so every capped turn fits.
  static let maxInlineAudioSeconds: Double =
    Double(maxInlineAudioBytes * 3 / 4 - 44) / 32_000.0

  /// Bytes the base64 audio part will occupy for an encoded payload of this size: base64
  /// emits 4 characters per 3 input bytes, padded.
  static func inlineAudioBytes(encodedByteCount: Int) -> Int {
    ((encodedByteCount + 2) / 3) * 4
  }

  /// The inlineData part for an encoded payload. Base64's alphabet (A-Za-z0-9+/=) needs no
  /// JSON escaping, so the envelope is spliced around it directly: running the multi-MB
  /// string through JSONSerialization would escape-scan and copy it a second time.
  static func audioPart(_ audio: (data: Data, mimeType: String)) -> String {
    "{\"inlineData\":{\"mimeType\":\"" + audio.mimeType + "\",\"data\":\""
      + audio.data.base64EncodedString() + "\"}}"
  }

  @discardableResult
  static func transcribe(
    audio: (data: Data, mimeType: String), apiKey: String, model: String,
    languageCodes: [String] = [],
    customVocabulary: [String] = [], smartTranscription: Bool = false, isRetry: Bool = false,
    completion:
      @escaping (
        Result<(text: String, latencyMs: Double, inputTokens: Int?, outputTokens: Int?), Error>
      ) -> Void
  ) -> CancellableRequest {
    let request = CancellableRequest()
    perform(
      audio: audio, apiKey: apiKey, model: model, languageCodes: languageCodes,
      customVocabulary: customVocabulary, smartTranscription: smartTranscription, isRetry: isRetry,
      scope: request, completion: completion)
    return request
  }

  /// `audio` is the turn's payload from RestAudioEncoder, encoded once and reused by the
  /// hedge, the fallback and both retries.
  static func perform(
    audio: (data: Data, mimeType: String),
    apiKey: String,
    model: String,
    languageCodes: [String] = [],
    customVocabulary: [String] = [],
    smartTranscription: Bool = false,
    isRetry: Bool = false,
    scope: CancellableRequest,
    completion:
      @escaping (
        Result<(text: String, latencyMs: Double, inputTokens: Int?, outputTokens: Int?), Error>
      ) -> Void
  ) {
    guard !scope.isCancelled else { return }
    let startTime = ProcessInfo.processInfo.systemUptime
    guard !apiKey.isEmpty else {
      completion(
        .failure(
          NSError(
            domain: "Tok", code: -1,
            userInfo: [NSLocalizedDescriptionKey: "Add a Gemini API key in Tok Settings."])))
      return
    }

    // Size the request before building it: a payload past the inline limit can only fail,
    // and base64-encoding megabytes first would delay that failure.
    guard inlineAudioBytes(encodedByteCount: audio.data.count) <= maxInlineAudioBytes else {
      Log.warn(
        "REST",
        "Recording is \(audio.data.count / 1024) KB as \(audio.mimeType), past the inline request limit - not sending."
      )
      completion(.failure(RESTResponse.recordingTooLongError()))
      return
    }

    guard let url = GeminiEndpoint.generateContentURL(for: model) else {
      completion(
        .failure(
          NSError(
            domain: "Tok", code: -2,
            userInfo: [NSLocalizedDescriptionKey: "Invalid Gemini REST model name."])))
      return
    }

    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
    request.timeoutInterval = 10.0

    do {
      request.httpBody = try requestBody(
        audio: audio, model: model, languageCodes: languageCodes,
        customVocabulary: customVocabulary,
        smartTranscription: smartTranscription)
    } catch {
      completion(
        .failure(
          NSError(
            domain: "Tok", code: -3,
            userInfo: [NSLocalizedDescriptionKey: "Failed to serialize REST JSON."])))
      return
    }

    let task = PostProcessingRedirectPolicy.transcriptionSession.dataTask(with: request) {
      data, response, error in
      scope.completedTask()
      guard !scope.isCancelled else { return }
      let elapsedMs = (ProcessInfo.processInfo.systemUptime - startTime) * 1000.0

      if let error = error {
        completion(.failure(error))
        return
      }

      guard let data = data else {
        completion(
          .failure(
            NSError(
              domain: "Tok", code: -4,
              userInfo: [NSLocalizedDescriptionKey: "No data received from Gemini REST API."])))
        return
      }

      // 429: per-minute throttles carry a short retryDelay - honor it once. Only a real
      // daily/hard quota (quotaId contains "PerDay") is terminal; anything else clears on
      // its own and is worth one retry if the wait is short.
      if (response as? HTTPURLResponse)?.statusCode == 429 {
        let bodyStr = String(data: data, encoding: .utf8) ?? ""
        if bodyStr.contains("PerDay") {
          completion(.failure(RESTResponse.dailyQuotaError()))
          return
        }
        if !isRetry,
          let delay = Self.rateLimitRetryDelay(
            from: data, response: response as? HTTPURLResponse)
        {
          Log.warn(
            "REST",
            "429 rate limited on \(model) - retrying once after \(String(format: "%.1f", delay))s.")
          scope.schedule(after: delay) {
            Self.perform(
              audio: audio, apiKey: apiKey, model: model, languageCodes: languageCodes,
              customVocabulary: customVocabulary, smartTranscription: smartTranscription,
              isRetry: true, scope: scope, completion: completion)
          }
          return
        }
        completion(.failure(RESTResponse.error(code: 429)))
        return
      }

      // Other non-2xx statuses get named failures instead of a JSON-parse error whose
      // text buries the cause. 400/401/403 are key problems (an invalid API key comes
      // back as 400 API_KEY_INVALID), 404 is a wrong/retired model name - none of them
      // is retryable, so fail immediately with the fix in the message.
      if let status = (response as? HTTPURLResponse)?.statusCode, !(200...299).contains(status) {
        completion(.failure(RESTResponse.error(code: status)))
        return
      }

      let json: [String: Any]
      do {
        json = try RESTResponse.decode(data)
      } catch {
        completion(.failure(error))
        return
      }

      // API-metered usage rides on every generateContent response.
      var inputTokens: Int? = nil
      var outputTokens: Int? = nil
      if let usage = json["usageMetadata"] as? [String: Any] {
        inputTokens = usage["promptTokenCount"] as? Int
        outputTokens = usage["candidatesTokenCount"] as? Int
      }

      switch Self.decodeTranscription(json, model: model) {
      case .text(let text):
        do {
          let transcript = try Self.validatedTranscript(text, model: model)
          completion(.success((transcript, elapsedMs, inputTokens, outputTokens)))
        } catch {
          completion(.failure(error))
        }
      case .empty:
        // Speech model returned empty transcription (e.g. silent or non-speech audio)
        completion(
          .success(
            (text: "", latencyMs: elapsedMs, inputTokens: inputTokens, outputTokens: outputTokens)
          ))
      case .truncated:
        Log.warn("REST", "Gemini stopped before the transcription finished; discarding it.")
        completion(.failure(RESTResponse.truncatedError()))
      case .blocked(let reason):
        Log.warn("REST", "Gemini blocked this transcription (\(reason)); nothing pasted.")
        completion(.failure(RESTResponse.blockedError()))
      case .malformed:
        completion(
          .failure(
            NSError(
              domain: "Tok", code: -6,
              userInfo: [
                NSLocalizedDescriptionKey: "Could not extract candidate text from response."
              ])))
      }
    }

    scope.start(task)
  }

  static func requestBody(
    audio: (data: Data, mimeType: String), model: String, languageCodes: [String],
    customVocabulary: [String], smartTranscription: Bool
  ) throws -> Data {
    let audioPart = Self.audioPart(audio)
    if ModelCapabilities.isDedicatedSTT(model) {
      var transcription: [String: Any] = ["mode": smartTranscription ? "SMART" : "VERBATIM"]
      if !languageCodes.isEmpty { transcription["languageCodes"] = languageCodes }
      if !customVocabulary.isEmpty { transcription["customVocabulary"] = customVocabulary }
      let generation = try jsonFragment(["audioTranscriptionConfig": transcription])
      return Data(
        ("{\"store\":false,\"contents\":[{\"parts\":[" + audioPart
          + "]}],\"generationConfig\":" + generation + "}").utf8)
    }

    // General Multimodal LLM (Prompt & System Instruction guided)
    // The live route polishes only when SMART transcription is on. Asking the fallback to
    // polish regardless made the same speech come back differently depending on which
    // route won the race, so the prompt now follows the same setting.
    var promptText =
      smartTranscription
      ? "Transcribe this audio precisely. Fix punctuation, capitalization, and grammar. Remove filler words (um, uh, you know). Preserve technical terms, acronyms, code snippets, numbers, and formatting. Output ONLY the polished transcription without commentary, explanations, or quotes."
      : "Transcribe this audio verbatim. Keep every spoken word, including fillers. Add only standard punctuation and capitalization. Output ONLY the transcription."
    var systemText =
      smartTranscription
      ? "You are a professional voice dictation engine. Transcribe and polish the spoken audio into clean text. Output ONLY the final text."
      : "You are a verbatim voice transcription engine. Write exactly what was said. Output ONLY the final text."

    if !languageCodes.isEmpty {
      let langList = languageCodes.joined(separator: ", ")
      promptText += "\nTarget language(s): \(langList)"
      systemText += "\nTarget language(s): \(langList)"
    }

    if !customVocabulary.isEmpty {
      let vocabList = customVocabulary.joined(separator: ", ")
      promptText += "\nCustom vocabulary & technical terms to recognize accurately: \(vocabList)"
      systemText += "\nCustom vocabulary: \(vocabList)"
    }

    let prompt = try jsonFragment(["text": promptText])
    let instruction = try jsonFragment(["parts": [["text": systemText]]])
    let generation: String
    if ModelCapabilities.isGemini4Family(model) {
      let thinkingLevel =
        ModelCapabilities.supportedThinkingLevels(model).contains("MINIMAL") ? "MINIMAL" : "LOW"
      generation = try jsonFragment([
        "thinkingConfig": ["thinkingLevel": thinkingLevel],
        "maxOutputTokens": ModelCapabilities.recommendedMaxOutputTokens(model),
      ])
    } else {
      generation = "{\"temperature\":0}"
    }
    let cacheControl =
      ModelCapabilities.supportsCacheControl(model)
      ? ",\"cacheControl\":{\"mode\":\"OFF\"}" : ""
    return Data(
      ("{\"store\":false,\"contents\":[{\"parts\":[" + audioPart + "," + prompt + "]}],"
        + "\"generationConfig\":" + generation + ","
        + "\"systemInstruction\":" + instruction + cacheControl + "}").utf8)
  }

  static func decodeTranscription(_ json: [String: Any], model: String)
    -> GenerateContentDecoder.Outcome
  {
    ModelCapabilities.isDedicatedSTT(model)
      ? GenerateContentDecoder.decodeAudioTranscription(json) : GenerateContentDecoder.decode(json)
  }

  static func validatedTranscript(_ text: String, model: String) throws -> String {
    // The gate catches general models answering the speaker instead of transcribing them.
    guard !ModelCapabilities.isDedicatedSTT(model) else { return text }
    let cleaned = RestValidationGate.clean(text)
    if let reason = RestValidationGate.rejectionReason(cleaned) {
      Log.warn("GATE", "REST result rejected (\(reason)); \(cleaned.count) characters withheld.")
      throw NSError(
        domain: "Tok", code: -7,
        userInfo: [
          NSLocalizedDescriptionKey: "REST result rejected by validation gate: \(reason)"
        ])
    }
    return cleaned
  }

  /// Serialize only the small metadata, leaving the already encoded audio part untouched.
  private static func jsonFragment(_ object: [String: Any]) throws -> String {
    String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
  }

  static func rateLimitRetryDelay(
    from data: Data, response: HTTPURLResponse?, now: Date = Date()
  ) -> TimeInterval? {
    let header = response?.value(forHTTPHeaderField: "Retry-After")
    let delay =
      header.flatMap { HTTPRetryAfter.delay($0, now: now) } ?? retryInfoDelay(from: data) ?? 2
    return delay <= 8 ? delay : nil
  }

  private static func retryInfoDelay(from data: Data) -> TimeInterval? {
    guard let body = String(data: data, encoding: .utf8) else { return nil }
    if let range = body.range(of: #""retryDelay"\s*:\s*"([0-9.]+)s""#, options: .regularExpression)
    {
      let match = body[range]
      let digits = match.drop(while: { !$0.isNumber }).prefix(while: { $0.isNumber || $0 == "." })
      return Double(digits)
    }
    return nil
  }
}
