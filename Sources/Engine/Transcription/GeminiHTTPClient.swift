// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation
import Synchronization

public enum GeminiEndpoint {
  private static let host = "generativelanguage.googleapis.com"
  private static let models = "https://\(host)/v1beta/models"
  public static func isValidModelID(_ model: String) -> Bool {
    let bytes = model.utf8
    return (1...128).contains(bytes.count) && model != "." && !model.contains("..")
      && bytes.allSatisfy {
        switch $0 {
        case 65...90, 97...122, 48...57, 46, 95, 45: true
        default: false
        }
      }
  }
  public static func modelURL(for model: String) -> URL? {
    guard isValidModelID(model) else { return nil }
    return URL(string: "\(models)/\(model)")
  }
  public static func generateContentURL(for model: String) -> URL? {
    guard isValidModelID(model) else { return nil }
    return URL(string: "\(models)/\(model):generateContent")
  }
  public static let bidiGenerateContentURL = URL(
    string:
      "wss://\(host)/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")!
  static let modelListURL = URL(string: "\(models)?pageSize=1")!
}

final class PostProcessingRedirectPolicy: NSObject, URLSessionTaskDelegate {
  static let session = GeminiHTTPClient.sharedSession
  static let transcriptionSession = GeminiHTTPClient.sharedSession
  static func makeSession(resourceTimeout: TimeInterval = 10) -> URLSession {
    GeminiHTTPClient.makeSession(resourceTimeout: resourceTimeout)
  }
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    // The API key must only go to the fixed Google endpoint.
    completionHandler(nil)
  }
}

enum GeminiHTTPClient {
  static let transcriptionResourceTimeout: TimeInterval = 35
  static let cleanupResourceTimeout: TimeInterval = 10
  // Share prewarmed TLS. Shorter resource deadlines are enforced per task.
  static let sharedSession = makeSession(resourceTimeout: transcriptionResourceTimeout)
  static func makeSession(resourceTimeout: TimeInterval = cleanupResourceTimeout) -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForResource = resourceTimeout
    configuration.urlCache = nil
    configuration.httpCookieStorage = nil
    return URLSession(
      configuration: configuration, delegate: PostProcessingRedirectPolicy(), delegateQueue: nil)
  }
  static func makeRequest(
    url: URL, method: String, apiKey: String, timeout: TimeInterval = 10,
    contentType: String? = nil, cachePolicy: URLRequest.CachePolicy = .useProtocolCachePolicy,
    httpBody: Data? = nil
  ) -> URLRequest {
    var request = URLRequest(url: url, cachePolicy: cachePolicy, timeoutInterval: timeout)
    request.httpMethod = method
    request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
    if let contentType { request.setValue(contentType, forHTTPHeaderField: "Content-Type") }
    request.httpBody = httpBody
    return request
  }
  static func prewarm(apiKey: String) {
    guard !apiKey.isEmpty else { return }
    let prewarmStart = ProcessInfo.processInfo.systemUptime
    let request = makeRequest(url: GeminiEndpoint.modelListURL, method: "GET", apiKey: apiKey)
    sharedSession.dataTask(with: request) { _, response, _ in
      let elapsedMs = (ProcessInfo.processInfo.systemUptime - prewarmStart) * 1000.0
      let status = (response as? HTTPURLResponse)?.statusCode ?? -1
      Log.debug(
        "REST", "Connection pre-warmed (\(String(format: "%.0f", elapsedMs))ms, HTTP \(status))")
    }.resume()
  }
  static func dataTask(
    with request: URLRequest, scope: CancellableRequest, resourceTimeout: TimeInterval? = nil,
    completion: @escaping (Data?, URLResponse?, Error?) -> Void
  ) {
    let finished = Atomic<Bool>(false)
    let task = sharedSession.dataTask(with: request) { data, response, error in
      guard !finished.exchange(true, ordering: .relaxed) else { return }
      scope.completedTask()
      completion(data, response, error)
    }
    if let resourceTimeout {
      scope.schedule(after: resourceTimeout) {
        guard !finished.exchange(true, ordering: .relaxed) else { return }
        task.cancel()
        scope.completedTask()
        completion(nil, nil, URLError(.timedOut))
      }
    }
    scope.start(task)
  }
}

final class CancellableRequest {
  let lock = NSLock()
  var cancelled = false
  private var task: URLSessionTask?
  var retry: DispatchWorkItem?
  private var children: [CancellableRequest] = []
  var isCancelled: Bool { lock.withLock { cancelled } }
  func attach(_ child: CancellableRequest) {
    guard child !== self else { return }
    let stop = lock.withLock {
      if !cancelled { children.append(child) }
      return cancelled
    }
    if stop { child.cancel() }
  }
  func start(_ task: URLSessionTask) {
    let stop = lock.withLock {
      if !cancelled { self.task = task }
      return cancelled
    }
    if stop { task.cancel() } else { task.resume() }
  }
  func schedule(after delay: TimeInterval, _ work: @escaping () -> Void) {
    let item = DispatchWorkItem { [weak self] in
      guard let self else { return }
      let stop = self.lock.withLock {
        self.retry = nil
        return self.cancelled
      }
      if !stop { work() }
    }
    lock.withLock {
      guard !cancelled else { return }
      retry = item
      DispatchQueue.global().asyncAfter(deadline: .now() + delay, execute: item)
    }
  }
  func completedTask() { clear(cancel: false) }
  func cancel() { clear(cancel: true) }
  private func clear(cancel: Bool) {
    let (active, timer, attached) = lock.withLock {
      if cancel { cancelled = true }
      defer {
        (task, retry) = (nil, nil)
        children.removeAll()
      }
      return (task, retry, children)
    }
    timer?.cancel()
    if cancel {
      active?.cancel()
      for child in attached { child.cancel() }
    }
  }
}

enum RESTResponse {
  static func dailyQuotaError() -> NSError {
    error(code: 429, message: "Daily Gemini quota reached. Try again after your quota resets.")
  }
  static func decode(_ data: Data) throws -> [String: Any] {
    guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw error(code: -5, message: "Gemini returned an unreadable response. Try again.")
    }
    if let failure = json["error"] as? [String: Any] {
      throw error(code: failure["code"] as? Int ?? -1)
    }
    return json
  }
  static func truncatedError() -> NSError {
    error(code: -20, message: "Transcription was cut short. Nothing pasted.")
  }
  static func blockedError() -> NSError {
    error(code: -21, message: "Transcription blocked by the service. Nothing pasted.")
  }
  static func recordingTooLongError() -> NSError {
    error(code: -22, message: "Recording too long for the backup route. Nothing pasted.")
  }
  static func error(code: Int) -> NSError {
    let message =
      switch code {
      case 400: "Gemini rejected the request. Check the API key and model in Tok Settings."
      case 401, 403: "API key rejected. Review the Gemini connection in Tok Settings."
      case 404: "Model unavailable. Review the model in Tok Settings."
      case 429: "Too many requests. Try again shortly."
      case 500...599: "Gemini is temporarily unavailable. Try again."
      default: "Gemini could not finish this request. Try again."
      }
    return error(code: code, message: message)
  }
  private static func error(code: Int, message: String) -> NSError {
    NSError(domain: "GeminiAPI", code: code, userInfo: [NSLocalizedDescriptionKey: message])
  }
}

enum GenerateContentDecoder {
  enum Outcome: Equatable {
    case text(String)
    case empty
    case blocked(reason: String)
    case truncated
    case malformed
  }
  private static let blockingReasons: Set<String> = [
    "SAFETY", "RECITATION", "BLOCKLIST", "PROHIBITED_CONTENT", "SPII", "IMAGE_SAFETY",
  ]
  static func decode(_ json: [String: Any]) -> Outcome { decode(json, audio: false) }
  static func decodeAudioTranscription(_ json: [String: Any]) -> Outcome {
    decode(json, audio: true)
  }
  private static func decode(_ json: [String: Any], audio: Bool) -> Outcome {
    // Check promptFeedback first because pre-generation blocks carry no candidates.
    if let feedback = json["promptFeedback"] as? [String: Any],
      let reason = feedback["blockReason"] as? String, !reason.isEmpty
    {
      return .blocked(reason: reason)
    }
    guard let candidate = (json["candidates"] as? [[String: Any]])?.first else { return .malformed }
    let parts = (candidate["content"] as? [String: Any])?["parts"] as? [[String: Any]] ?? []
    let text = parts.filter { $0["thought"] as? Bool != true }.compactMap { part -> String? in
      let plain = part["text"] as? String
      guard audio else { return plain }
      let transcription = (part["audioTranscription"] as? [String: Any])?["text"] as? String
      let segment = (transcription ?? plain)?.trimmingCharacters(in: .whitespacesAndNewlines)
      return segment?.isEmpty == false ? segment : nil
    }.joined(separator: audio ? " " : "")
    let finishReason = (candidate["finishReason"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    switch finishReason {
    case "STOP": return text.isEmpty ? .empty : .text(text)
    case nil:
      // Non-streaming requests always state a finish reason; a missing one is incomplete.
      return text.isEmpty ? .malformed : .truncated
    case "MAX_TOKENS": return .truncated
    case let reason? where blockingReasons.contains(reason): return .blocked(reason: reason)
    default: return text.isEmpty ? .empty : .truncated
    }
  }
}

enum HTTPRetryAfter {
  static func delay(_ header: String, now: Date) -> TimeInterval? {
    let value = header.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
    guard !value.isEmpty else { return nil }
    if value.utf8.allSatisfy({ (48...57).contains($0) }) { return Double(value) ?? .infinity }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.isLenient = false
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
    if let date = formatter.date(from: value) { return max(0, date.timeIntervalSince(now)) }
    // RFC 850 uses a two-digit year and a moving century window ending 50 years from now.
    formatter.twoDigitStartDate = formatter.calendar!.date(byAdding: .year, value: -50, to: now)
    formatter.dateFormat = "EEEE, dd-MMM-yy HH:mm:ss 'GMT'"
    if let date = formatter.date(from: value) { return max(0, date.timeIntervalSince(now)) }
    formatter.dateFormat = "EEE MMM d HH:mm:ss yyyy"
    let asctime = value.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ")
    return formatter.date(from: asctime).map { max(0, $0.timeIntervalSince(now)) }
  }
}

struct GeminiRestClient {
  typealias Audio = (data: Data, mimeType: String)
  typealias Transcript = (text: String, latencyMs: Double, inputTokens: Int?, outputTokens: Int?)
  typealias Completion = (Result<Transcript, Error>) -> Void
  /// Documented inline generateContent body ceiling (20 MB, including base64 expansion).
  static let maxInlineAudioBytes = 20 * 1024 * 1024
  /// Seconds of 16 kHz 16-bit mono WAV fitting under maxInlineAudioBytes (~491 s).
  static let maxInlineAudioSeconds: Double = Double(maxInlineAudioBytes * 3 / 4 - 44) / 32_000.0
  static func inlineAudioBytes(encodedByteCount: Int) -> Int { ((encodedByteCount + 2) / 3) * 4 }
  /// Base64 needs no JSON escaping, so splicing avoids a second copy via JSONSerialization.
  static func audioPart(_ audio: Audio) -> String {
    "{\"inlineData\":{\"mimeType\":\"" + audio.mimeType + "\",\"data\":\""
      + audio.data.base64EncodedString() + "\"}}"
  }
  @discardableResult static func transcribe(
    audio: Audio, apiKey: String, model: String, languageCodes: [String] = [],
    customVocabulary: [String] = [], smartTranscription: Bool = false, isRetry: Bool = false,
    scope: CancellableRequest = CancellableRequest(),
    completion: @escaping Completion
  ) -> CancellableRequest {
    perform(
      audio: audio, apiKey: apiKey, model: model, languageCodes: languageCodes,
      customVocabulary: customVocabulary, smartTranscription: smartTranscription, isRetry: isRetry,
      scope: scope, completion: completion)
    return scope
  }
  static func perform(
    audio: Audio, apiKey: String, model: String, languageCodes: [String] = [],
    customVocabulary: [String] = [], smartTranscription: Bool = false, isRetry: Bool = false,
    scope: CancellableRequest, completion: @escaping Completion
  ) {
    guard !scope.isCancelled else { return }
    let startTime = ProcessInfo.processInfo.systemUptime
    guard !apiKey.isEmpty else {
      return completion(.failure(tokError(-1, "Add a Gemini API key in Tok Settings.")))
    }
    guard inlineAudioBytes(encodedByteCount: audio.data.count) <= maxInlineAudioBytes else {
      Log.warn(
        "REST",
        "Recording is \(audio.data.count / 1024) KB as \(audio.mimeType), past the inline request limit - not sending."
      )
      return completion(.failure(RESTResponse.recordingTooLongError()))
    }
    guard let url = GeminiEndpoint.generateContentURL(for: model) else {
      return completion(.failure(tokError(-2, "Invalid Gemini REST model name.")))
    }
    guard
      let body = try? requestBody(
        audio: audio, model: model, languageCodes: languageCodes,
        customVocabulary: customVocabulary, smartTranscription: smartTranscription)
    else { return completion(.failure(tokError(-3, "Failed to serialize REST JSON."))) }
    guard !scope.isCancelled else { return }
    let request = GeminiHTTPClient.makeRequest(
      url: url, method: "POST", apiKey: apiKey, timeout: 10.0, contentType: "application/json",
      httpBody: body)
    GeminiHTTPClient.dataTask(with: request, scope: scope) { data, response, error in
      guard !scope.isCancelled else { return }
      let elapsedMs = (ProcessInfo.processInfo.systemUptime - startTime) * 1000.0
      if let error { return completion(.failure(error)) }
      guard let data else {
        return completion(.failure(tokError(-4, "No data received from Gemini REST API.")))
      }
      let http = response as? HTTPURLResponse
      if http?.statusCode == 429 {
        if String(data: data, encoding: .utf8)?.contains("PerDay") == true {
          return completion(.failure(RESTResponse.dailyQuotaError()))
        }
        if !isRetry, let delay = rateLimitRetryDelay(from: data, response: http) {
          Log.warn("REST", "429 rate limited on \(model) - retrying once after \(delay)s.")
          return scope.schedule(after: delay) {
            perform(
              audio: audio, apiKey: apiKey, model: model, languageCodes: languageCodes,
              customVocabulary: customVocabulary, smartTranscription: smartTranscription,
              isRetry: true, scope: scope, completion: completion)
          }
        }
      }
      completion(
        Result {
          if let status = http?.statusCode, !(200...299).contains(status) {
            throw RESTResponse.error(code: status)
          }
          let json = try RESTResponse.decode(data)
          let usage = json["usageMetadata"] as? [String: Any]
          let text: String
          switch decodeTranscription(json, model: model) {
          case .text(let value): text = try validatedTranscript(value, model: model)
          case .empty: text = ""
          case .truncated:
            Log.warn("REST", "Gemini stopped before the transcription finished; discarding it.")
            throw RESTResponse.truncatedError()
          case .blocked(let reason):
            Log.warn("REST", "Gemini blocked this transcription (\(reason)); nothing pasted.")
            throw RESTResponse.blockedError()
          case .malformed: throw tokError(-6, "Could not extract candidate text from response.")
          }
          return (
            text, elapsedMs, usage?["promptTokenCount"] as? Int,
            usage?["candidatesTokenCount"] as? Int
          )
        })
    }
  }
  static func transcriptionConfig(_ smart: Bool, _ languages: [String], _ vocabulary: [String])
    -> [String: Any]
  {
    var config: [String: Any] = ["mode": smart ? "SMART" : "VERBATIM"]
    if !languages.isEmpty { config["languageCodes"] = languages }
    if !vocabulary.isEmpty { config["customVocabulary"] = vocabulary }
    return config
  }
  static func requestBody(
    audio: Audio, model: String, languageCodes: [String], customVocabulary: [String],
    smartTranscription: Bool
  ) throws -> Data {
    let audioPart = Self.audioPart(audio)
    if ModelCapabilities.isDedicatedSTT(model) {
      let transcription = transcriptionConfig(smartTranscription, languageCodes, customVocabulary)
      let generation = try jsonFragment(["audioTranscriptionConfig": transcription])
      return Data(
        ("{\"store\":false,\"contents\":[{\"parts\":[" + audioPart + "]}],\"generationConfig\":"
          + generation + "}").utf8)
    }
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
      ModelCapabilities.supportsCacheControl(model) ? ",\"cacheControl\":{\"mode\":\"OFF\"}" : ""
    return Data(
      ("{\"store\":false,\"contents\":[{\"parts\":[" + audioPart + "," + prompt + "]}],"
        + "\"generationConfig\":" + generation + "," + "\"systemInstruction\":" + instruction
        + cacheControl + "}").utf8)
  }
  static func decodeTranscription(_ json: [String: Any], model: String)
    -> GenerateContentDecoder.Outcome
  {
    ModelCapabilities.isDedicatedSTT(model)
      ? GenerateContentDecoder.decodeAudioTranscription(json) : GenerateContentDecoder.decode(json)
  }
  static func validatedTranscript(_ text: String, model: String) throws -> String {
    // Only general models need guarding against answering the speaker instead of transcribing.
    guard !ModelCapabilities.isDedicatedSTT(model) else { return text }
    let cleaned = RestValidationGate.clean(text)
    if let reason = RestValidationGate.rejectionReason(cleaned) {
      Log.warn("GATE", "REST result rejected (\(reason)); \(cleaned.count) characters withheld.")
      throw tokError(-7, "REST result rejected by validation gate: \(reason)")
    }
    return cleaned
  }
  static func rateLimitRetryDelay(from data: Data, response: HTTPURLResponse?, now: Date = Date())
    -> TimeInterval?
  {
    let header = response?.value(forHTTPHeaderField: "Retry-After")
    let delay =
      header.flatMap { HTTPRetryAfter.delay($0, now: now) } ?? retryInfoDelay(from: data) ?? 2
    return delay <= 8 ? delay : nil
  }
  private static func retryInfoDelay(from data: Data) -> TimeInterval? {
    guard let body = String(data: data, encoding: .utf8),
      let range = body.range(of: #""retryDelay"\s*:\s*"([0-9.]+)s""#, options: .regularExpression)
    else { return nil }
    let digits = body[range].drop(while: { !$0.isNumber }).prefix(while: {
      $0.isNumber || $0 == "."
    })
    return Double(digits)
  }
  private static func jsonFragment(_ object: [String: Any]) throws -> String {
    String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
  }
  private static func tokError(_ code: Int, _ message: String) -> NSError {
    NSError(domain: "Tok", code: code, userInfo: [NSLocalizedDescriptionKey: message])
  }
}

enum RestValidationGate {
  static func clean(_ text: String) -> String {
    var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if s.hasPrefix("```") {
      s = s.replacingOccurrences(of: "```[a-z]*\n?", with: "", options: .regularExpression)
      s = s.replacingOccurrences(of: "```", with: "").trimmingCharacters(
        in: .whitespacesAndNewlines)
    }
    for label in ["CLEAN:", "Clean:", "Transcript:", "TRANSCRIPT:", "Transcription:"]
    where s.hasPrefix(label) {
      s = String(s.dropFirst(label.count)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    if s.count > 1, s.hasPrefix("\""), s.hasSuffix("\"") { s = String(s.dropFirst().dropLast()) }
    return s
  }
  private static let answerPattern = try! NSRegularExpression(
    pattern:
      #"^(here('s| is) (the |your )?(transcript|transcription)\b|the (audio|recording|speaker) (says|said|contains)\b|this (audio|recording) (contains|is)\b|i can('|no)t (transcribe|process) (this|the|that)\b|i('m| am) (sorry, but i can('|no)t|unable to) (transcribe|process)\b)"#,
    options: [.caseInsensitive])
  private static let selfReferencePattern = try! NSRegularExpression(
    pattern:
      #"as an ai[,.]|as an ai (language model|assistant|model)\b|i('m| am) (just )?an ai[,.]|i('m| am) (just )?an ai (assistant|language model|model)\b"#,
    options: [.caseInsensitive])
  /// nil = pass. Keeps only framing that is near-certainly the model's own voice.
  static func rejectionReason(_ cleaned: String) -> String? {
    let range = NSRange(cleaned.startIndex..., in: cleaned)
    if selfReferencePattern.firstMatch(in: cleaned, range: range) != nil {
      return "ai_selfreference"
    }
    if answerPattern.firstMatch(in: cleaned, range: range) != nil { return "answer_pattern" }
    return nil
  }
}
