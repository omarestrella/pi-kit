import Foundation
import JavaScriptCore

/// The requests behind `fetch`. It keeps no cookies or cache, and leaves
/// timeouts to the caller, because a model can think for minutes.
@MainActor
final class HTTPClient: NSObject {
  /// The JavaScript functions a request answers.
  struct Callbacks {
    let response: JSValue
    /// Returns false to pause the request.
    let chunk: JSValue
    /// Gets a message when the request failed.
    let end: JSValue
  }

  private struct Request {
    let task: URLSessionDataTask
    let redirect: String
    let callbacks: Callbacks
    var isPaused = false
  }

  private weak var context: JSContext?
  private var requests: [Int: Request] = [:]
  // Delegate calls come on the main queue, where the context lives.
  private lazy var session = URLSession(
    configuration: Self.configuration, delegate: self, delegateQueue: .main
  )

  private static var configuration: URLSessionConfiguration {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpCookieAcceptPolicy = .never
    configuration.httpShouldSetCookies = false
    configuration.urlCache = nil
    configuration.timeoutIntervalForRequest = 60 * 60
    return configuration
  }

  init(context: JSContext) {
    self.context = context
  }

  func start(_ id: Int, _ request: JSValue, _ callbacks: Callbacks) {
    let text: (String) -> String = { request.forProperty($0)?.toString() ?? "" }

    guard let url = URL(string: text("url")), ["http", "https"].contains(url.scheme) else {
      callbacks.end.call(withArguments: ["Only HTTP and HTTPS requests are supported"])
      return
    }

    var urlRequest = URLRequest(url: url)
    urlRequest.httpMethod = text("method")
    urlRequest.allHTTPHeaderFields = request.forProperty("headers")?.toDictionary() as? [String: String]

    if let body = request.forProperty("body"), body.isString {
      urlRequest.httpBody = Data(body.toString().utf8)
    }

    let task = session.dataTask(with: urlRequest)
    task.taskDescription = String(id)
    requests[id] = Request(task: task, redirect: text("redirect"), callbacks: callbacks)
    task.resume()
  }

  func resume(_ id: Int) {
    guard requests[id]?.isPaused == true else {
      return
    }

    requests[id]?.isPaused = false
    requests[id]?.task.resume()
  }

  func cancel(_ id: Int) {
    requests.removeValue(forKey: id)?.task.cancel()
  }

  func close() {
    requests = [:]
    session.invalidateAndCancel()
  }

  private func finish(_ id: Int, failure: String?) {
    guard let request = requests.removeValue(forKey: id) else {
      return
    }

    request.task.cancel()
    request.callbacks.end.call(withArguments: [failure ?? NSNull()])
  }

  private func receive(_ response: URLResponse, for id: Int) -> Bool {
    guard let request = requests[id] else {
      return false
    }

    guard let response = response as? HTTPURLResponse else {
      finish(id, failure: "The server did not send an HTTP response")
      return false
    }

    var headers: [String: String] = [:]
    for (name, value) in response.allHeaderFields {
      headers["\(name)".lowercased()] = "\(value)"
    }
    request.callbacks.response.call(withArguments: [
      [
        "url": response.url?.absoluteString ?? "",
        "status": response.statusCode,
        "statusText": HTTPURLResponse.localizedString(forStatusCode: response.statusCode),
        "headers": headers,
      ] as [String: Any],
    ])

    return true
  }

  private func receive(_ data: Data, for id: Int) {
    guard let request = requests[id], let bytes = arrayBuffer(data) else {
      return
    }

    let wantsMore = request.callbacks.chunk.call(withArguments: [bytes])?.toBool() ?? false

    if !wantsMore, requests[id]?.isPaused == false {
      requests[id]?.isPaused = true
      request.task.suspend()
    }
  }

  private func arrayBuffer(_ data: Data) -> JSValue? {
    guard let context, let global = context.jsGlobalContextRef else {
      return nil
    }

    let bytes = UnsafeMutableRawPointer.allocate(byteCount: max(1, data.count), alignment: 1)
    data.copyBytes(to: UnsafeMutableRawBufferPointer(start: bytes, count: data.count))
    let buffer = JSObjectMakeArrayBufferWithBytesNoCopy(
      global, bytes, data.count, { bytes, _ in bytes?.deallocate() }, nil, nil
    )

    return buffer.flatMap { JSValue(jsValueRef: $0, in: context) }
  }
}

extension HTTPClient: URLSessionDataDelegate {
  nonisolated func urlSession(
    _: URLSession, task: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
  ) {
    MainActor.assumeIsolated {
      let id = task.id

      switch requests[id]?.redirect {
      case "follow":
        completionHandler(Self.redirected(request, from: task.originalRequest?.url))
      case "error":
        finish(id, failure: "The server redirected the request")
        completionHandler(nil)
      default:
        // `manual`: the redirect itself is the response.
        completionHandler(nil)
      }
    }
  }

  nonisolated func urlSession(
    _: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
  ) {
    MainActor.assumeIsolated {
      completionHandler(receive(response, for: dataTask.id) ? .allow : .cancel)
    }
  }

  nonisolated func urlSession(_: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    MainActor.assumeIsolated { receive(data, for: dataTask.id) }
  }

  nonisolated func urlSession(
    _: URLSession, task: URLSessionTask, didCompleteWithError error: Error?
  ) {
    MainActor.assumeIsolated { finish(task.id, failure: error.map(Self.message(for:))) }
  }
}

extension HTTPClient {
  /// A redirect to another origin goes on without the headers that can hold a
  /// key. `URLSession` drops only `Authorization`, and providers have their own.
  private static func redirected(_ request: URLRequest, from original: URL?) -> URLRequest {
    func origin(_ url: URL?) -> [String?] { [url?.scheme, url?.host(), url?.port.map(String.init)] }

    guard origin(request.url) != origin(original) else {
      return request
    }

    var request = request
    for name in (request.allHTTPHeaderFields ?? [:]).keys where !["accept", "content-type"].contains(name.lowercased()) {
      request.setValue(nil, forHTTPHeaderField: name)
    }

    return request
  }

  /// Failures that can pass on their own, such as a connection cut off when the
  /// app is left. Others, such as a bad certificate, fail the same way again.
  private static let temporaryFailures: Set<URLError.Code> = [
    .networkConnectionLost, .notConnectedToInternet, .timedOut, .cannotFindHost, .cannotConnectToHost,
    .dnsLookupFailed, .secureConnectionFailed, .dataNotAllowed, .callIsActive, .internationalRoamingOff,
  ]

  /// Pi tries again only after an error whose words it knows. It knows "Network
  /// error", and not "The network connection was lost.", which is what Apple says.
  static func message(for error: any Error) -> String {
    guard let code = (error as? URLError)?.code, temporaryFailures.contains(code) else {
      return error.localizedDescription
    }

    return "Network error: \(error.localizedDescription)"
  }
}

private extension URLSessionTask {
  /// The id `HTTPClient.start` gave the request.
  var id: Int { taskDescription.flatMap(Int.init) ?? 0 }
}
