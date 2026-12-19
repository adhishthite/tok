// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

final class PostProcessingRedirectPolicy: NSObject, URLSessionTaskDelegate {
  static let session = makeSession()
  static let transcriptionSession = makeSession(resourceTimeout: 35)

  static func makeSession(resourceTimeout: TimeInterval = 10) -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForResource = resourceTimeout
    configuration.urlCache = nil
    configuration.httpCookieStorage = nil
    return URLSession(
      configuration: configuration, delegate: PostProcessingRedirectPolicy(), delegateQueue: nil)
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
