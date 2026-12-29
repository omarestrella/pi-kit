import Foundation
import JavaScriptCore

/// A JavaScriptCore context, and what the web platform in `src/platform` needs
/// from the system. `src/platform/host.ts` declares the other side.
@MainActor
final class ScriptHost {
  let context: JSContext
  private let http: HTTPClient
  private let log: (String) -> Void
  private var timers: [Int: DispatchSourceTimer] = [:]
  private var calls: [Int: CheckedContinuation<String, Error>] = [:]
  private var lastID = 0
  private var isClosed = false

  init(log: @escaping (String) -> Void) throws {
    guard let context = JSContext() else {
      throw AgentError(.failed, "JavaScriptCore is unavailable")
    }

    self.context = context
    self.log = log
    http = HTTPClient(context: context)
    context.exceptionHandler = { context, exception in
      context?.exception = exception
      let message = exception?.toString() ?? "unknown error"
      MainActor.assumeIsolated { log("[error] Uncaught \(message)") }
    }
    context.setObject(platform(), forKeyedSubscript: "__piKitHost" as NSString)
  }

  /// Runs a script, and throws what it throws.
  func evaluate(_ source: String, url: URL) throws {
    context.exception = nil
    context.evaluateScript(source, withSourceURL: url)

    if let exception = context.exception {
      context.exception = nil
      throw AgentError(.failed, exception.toString())
    }
  }

  /// Calls a method that takes a string and resolves to one.
  func call(_ object: JSValue, _ method: String, _ argument: String) async throws -> String {
    try Task.checkCancellation()

    guard !isClosed else {
      throw CancellationError()
    }

    let id = nextID()

    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        calls[id] = continuation
        let fulfill: @convention(block) (String) -> Void = { [weak self] value in
          MainActor.assumeIsolated { self?.finish(id, .success(value)) }
        }
        let reject: @convention(block) (String) -> Void = { [weak self] reason in
          MainActor.assumeIsolated { self?.finish(id, .failure(AgentError(.failed, reason))) }
        }

        guard let promise = object.invokeMethod(method, withArguments: [argument]), promise.isObject else {
          finish(id, .failure(AgentError(.failed, "PiKit has no \(method)")))
          return
        }

        promise.invokeMethod("then", withArguments: [fulfill, reject])
      }
    } onCancel: {
      Task { @MainActor in self.finish(id, .failure(CancellationError())) }
    }
  }

  /// Calls a method that takes a string and returns one.
  func run(_ object: JSValue, _ method: String, _ argument: String) throws -> String {
    guard !isClosed, let answer = object.invokeMethod(method, withArguments: [argument]), answer.isString else {
      throw AgentError(.failed, "PiKit did not answer")
    }
    return answer.toString()
  }

  /// Calls a method that takes a string, and does not wait for it.
  func send(_ object: JSValue, _ method: String, _ argument: String) {
    if !isClosed {
      object.invokeMethod(method, withArguments: [argument])
    }
  }

  /// Stops timers and requests, and ends calls that are still waiting.
  func close() {
    guard !isClosed else {
      return
    }

    isClosed = true
    timers.values.forEach { $0.cancel() }
    timers = [:]
    http.close()

    for id in Array(calls.keys) {
      finish(id, .failure(CancellationError()))
    }

    context.exceptionHandler = nil
    JSGarbageCollect(context.jsGlobalContextRef)
  }

  private func finish(_ id: Int, _ result: Result<String, Error>) {
    calls.removeValue(forKey: id)?.resume(with: result)
  }

  private func nextID() -> Int {
    lastID += 1
    return lastID
  }

  private func startTimer(_ milliseconds: Double, _ callback: JSValue) -> Int {
    let id = nextID()
    let timer = DispatchSource.makeTimerSource(queue: .main)
    // A delay too long for an integer never comes.
    timer.schedule(deadline: .now() + .milliseconds(Int(min(milliseconds.rounded(.up), 1e12))))
    timer.setEventHandler { [weak self] in
      MainActor.assumeIsolated {
        self?.stopTimer(id)
        callback.call(withArguments: [])
      }
    }
    timers[id] = timer
    timer.resume()

    return id
  }

  private func stopTimer(_ id: Int) {
    timers.removeValue(forKey: id)?.cancel()
  }

  private func platform() -> JSValue {
    let platform = JSValue(newObjectIn: context)!
    let set: (String, Any) -> Void = { name, block in
      platform.setObject(block, forKeyedSubscript: name as NSString)
    }

    set("setTimer", { [weak self] (callback: JSValue, milliseconds: Double) in
      MainActor.assumeIsolated {
        guard let self, !self.isClosed else {
          return 0
        }
        return self.startTimer(milliseconds, callback)
      }
    } as @convention(block) (JSValue, Double) -> Int)
    set("clearTimer", { [weak self] (id: Int) in
      MainActor.assumeIsolated { self?.stopTimer(id) }
    } as @convention(block) (Int) -> Void)
    set("now", { ProcessInfo.processInfo.systemUptime * 1000 } as @convention(block) () -> Double)
    set("randomBytes", { (count: Int) in
      (0 ..< max(0, count)).map { _ in Int(UInt8.random(in: .min ... .max)) }
    } as @convention(block) (Int) -> [Int])
    set("randomUUID", { UUID().uuidString.lowercased() } as @convention(block) () -> String)
    set("parseURL", { (input: String, base: JSValue) in
      let parts: Any? = WebURL.parse(input, base: base.isString ? base.toString() : nil)
      return parts ?? NSNull()
    } as @convention(block) (String, JSValue) -> Any)
    set("startFetch", { [weak self] (request: JSValue, onResponse: JSValue, onChunk: JSValue, onEnd: JSValue) in
      MainActor.assumeIsolated {
        guard let self, !self.isClosed else {
          return 0
        }
        let id = self.nextID()
        self.http.start(id, request, .init(response: onResponse, chunk: onChunk, end: onEnd))
        return id
      }
    } as @convention(block) (JSValue, JSValue, JSValue, JSValue) -> Int)
    set("resumeFetch", { [weak self] (id: Int) in
      MainActor.assumeIsolated { self?.http.resume(id) }
    } as @convention(block) (Int) -> Void)
    set("cancelFetch", { [weak self] (id: Int) in
      MainActor.assumeIsolated { self?.http.cancel(id) }
    } as @convention(block) (Int) -> Void)
    set("log", { [log] (level: String, message: String) in
      MainActor.assumeIsolated { log("[\(level)] \(message)") }
    } as @convention(block) (String, String) -> Void)

    return platform
  }
}
