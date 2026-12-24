import Foundation
import JavaScriptCore

/// The JavaScriptCore context Pi runs in, and the functions it calls in Swift.
/// `src/host/native.ts` declares the other side of the bridge.
@MainActor
final class AgentRuntime {
  let host: ScriptHost
  let entry: JSValue
  let functions = SwiftFunctions()
  private let database: LazyDatabase

  init(
    folder: URL, storage: URL, providers: [ModelProvider] = [], credentials: AgentCredentials,
    events: PiAgent.Events
  ) throws {
    try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
    database = LazyDatabase(url: storage.appendingPathComponent("agent.sqlite"))
    host = try ScriptHost(log: events.log)
    host.context.setObject(
      Self.bridge(
        files: FolderFiles(root: folder), database: database, providers: providers, credentials: credentials,
        functions: functions, events: events, in: host.context
      ),
      forKeyedSubscript: "__piKitNativeRaw" as NSString
    )
    host.context.evaluateScript(Self.prelude)

    guard
      let url = Bundle.module.url(forResource: "pi-kit", withExtension: "js"),
      let source = try? String(contentsOf: url, encoding: .utf8)
    else {
      throw AgentError(.failed, "The agent bundle is missing")
    }

    try host.evaluate(source, url: url)
    entry = host.context.objectForKeyedSubscript("piKit")
    functions.runtime = self
  }

  func close() {
    functions.cancelAll()
    host.close()
    database.close()
  }

  /// Calls one of the bundle's entry points, which take and resolve to JSON.
  @discardableResult
  func invoke(_ method: String, _ argument: [String: Any]) async throws -> Any? {
    let json = String(decoding: try JSONSerialization.data(withJSONObject: argument), as: UTF8.self)
    let text = try await host.call(entry, method, json)

    guard
      let outcome = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
    else {
      throw AgentError(.failed, "The agent returned no outcome")
    }

    guard outcome["ok"] as? Bool == true else {
      throw AgentError(
        (outcome["code"] as? String).flatMap(AgentError.Code.init) ?? .failed,
        outcome["message"] as? String ?? "The agent failed"
      )
    }

    return outcome["value"] is NSNull ? nil : outcome["value"]
  }

  /// Opens the database on its first use, so listing models leaves no file.
  private final class LazyDatabase {
    private let url: URL
    private var opened: AgentDatabase?
    private var isClosed = false

    init(url: URL) {
      self.url = url
    }

    func rows(_ sql: String, _ parameters: [Any]) throws -> [[String: Any]] {
      guard !isClosed else {
        throw AgentDatabase.Failure(message: "The database is closed")
      }
      let database = try opened ?? AgentDatabase(url: url)
      opened = database
      return try database.rows(sql, parameters)
    }

    func close() {
      isClosed = true
      opened?.close()
    }
  }

  /// Turns the raw bridge's callback functions into promise-returning ones.
  private static let prelude = """
  (() => {
    const raw = globalThis.__piKitNativeRaw;
    const promised = (call) => (...args) =>
      new Promise((resolve, reject) => call(...args, resolve, reject));

    globalThis.__piKitNative = {
      files: raw.files,
      database: raw.database,
      credential: (provider) => raw.credential(provider),
      saveCredential: (provider, credential) => raw.saveCredential(provider, credential),
      refreshCredential: promised(raw.refreshCredential),
      providerModels: (provider) => raw.providerModels(provider),
      runHandler: promised(raw.runHandler),
      cancelCall: (callId) => raw.cancelCall(callId),
      transcript: (update) => raw.transcript(update),
      filesChanged: (paths) => raw.filesChanged(paths),
    };
  })();
  """

  private static func bridge(
    files: FolderFiles,
    database: LazyDatabase,
    providers: [ModelProvider],
    credentials: AgentCredentials,
    functions: SwiftFunctions,
    events: PiAgent.Events,
    in context: JSContext
  ) -> JSValue {
    let bridge = JSValue(newObjectIn: context)!
    let fileBridge = JSValue(newObjectIn: context)!
    let databaseBridge = JSValue(newObjectIn: context)!

    func result(_ work: () throws -> Any) -> NSDictionary {
      do {
        return ["ok": true, "value": try work()]
      } catch let failure as FolderFiles.Failure {
        return ["ok": false, "code": failure.code, "message": failure.message]
      } catch {
        return ["ok": false, "code": "unknown", "message": error.localizedDescription]
      }
    }

    let set: (JSValue, String, Any) -> Void = { object, name, block in
      object.setObject(block, forKeyedSubscript: name as NSString)
    }

    set(fileBridge, "info", { (path: String) in result { try files.info(path) } } as @convention(block) (String) -> NSDictionary)
    set(fileBridge, "list", { (path: String) in result { try files.list(path) } } as @convention(block) (String) -> NSDictionary)
    set(fileBridge, "readText", { (path: String) in result { try files.readText(path) } } as @convention(block) (String) -> NSDictionary)
    set(fileBridge, "readBase64", { (path: String) in
      result { try files.read(path).base64EncodedString() }
    } as @convention(block) (String) -> NSDictionary)
    set(fileBridge, "writeText", { (path: String, text: String) in
      result { try files.write(path, Data(text.utf8)); return NSNull() }
    } as @convention(block) (String, String) -> NSDictionary)
    set(fileBridge, "writeBase64", { (path: String, base64: String) in
      result {
        guard let data = Data(base64Encoded: base64) else {
          throw FolderFiles.Failure(code: "invalid", message: "Invalid base64 content")
        }

        try files.write(path, data)

        return NSNull()
      }
    } as @convention(block) (String, String) -> NSDictionary)
    set(fileBridge, "createDir", { (path: String, recursive: Bool) in
      result { try files.createDirectory(path, recursive: recursive); return NSNull() }
    } as @convention(block) (String, Bool) -> NSDictionary)
    set(fileBridge, "remove", { (path: String, recursive: Bool) in
      result { try files.remove(path, recursive: recursive); return NSNull() }
    } as @convention(block) (String, Bool) -> NSDictionary)
    set(fileBridge, "rename", { (from: String, to: String) in
      result { try files.rename(from, to); return NSNull() }
    } as @convention(block) (String, String) -> NSDictionary)
    set(bridge, "files", fileBridge)

    set(databaseBridge, "rows", { (sql: String, parameters: [Any]) in
      result { try database.rows(sql, parameters) }
    } as @convention(block) (String, [Any]) -> NSDictionary)
    set(databaseBridge, "close", { database.close() } as @convention(block) () -> Void)
    set(bridge, "database", databaseBridge)

    set(bridge, "credential", { (provider: String) -> Any in
      MainActor.assumeIsolated { credentials.credential(for: provider) } ?? NSNull()
    } as @convention(block) (String) -> Any)
    set(bridge, "saveCredential", { (provider: String, credential: JSValue) in
      let value = credential.isNull || credential.isUndefined ? nil : credential.toString()
      MainActor.assumeIsolated { credentials.saveCredential(value, for: provider) }
    } as @convention(block) (String, JSValue) -> Void)
    set(bridge, "refreshCredential", { (provider: String, resolve: JSValue, reject: JSValue) in
      MainActor.assumeIsolated {
        _ = Task { @MainActor in
          do {
            resolve.call(withArguments: [try await credentials.refreshCredential(for: provider)])
          } catch {
            let failure = JSValue(newErrorFromMessage: error.localizedDescription, in: reject.context)
            reject.call(withArguments: [failure as Any])
          }
        }
      }
    } as @convention(block) (String, JSValue, JSValue) -> Void)
    set(bridge, "providerModels", { (id: String) -> String in
      MainActor.assumeIsolated {
        let models = providers.first { $0.id == id }?.models() ?? []
        do {
          return String(decoding: try JSONEncoder().encode(models), as: UTF8.self)
        } catch {
          events.log("[error] The models of \(id) did not encode: \(error)")
          return "[]"
        }
      }
    } as @convention(block) (String) -> String)
    set(bridge, "runHandler", { (callID: String, id: String, call: String, resolve: JSValue, reject: JSValue) in
      MainActor.assumeIsolated {
        functions.start(callID, id, call) { outcome in
          switch outcome {
          case .success(let reply):
            resolve.call(withArguments: [reply])
          case .failure(let error):
            let failure = JSValue(newErrorFromMessage: error.localizedDescription, in: reject.context)
            reject.call(withArguments: [failure as Any])
          }
        }
      }
    } as @convention(block) (String, String, String, JSValue, JSValue) -> Void)
    set(bridge, "cancelCall", { (id: String) in
      MainActor.assumeIsolated { functions.cancel(id) }
    } as @convention(block) (String) -> Void)
    set(bridge, "transcript", { (update: String) in
      MainActor.assumeIsolated {
        do {
          events.transcript(try JSONDecoder().decode(TranscriptUpdate.self, from: Data(update.utf8)))
        } catch {
          events.log("[error] The transcript update did not decode: \(error)")
        }
      }
    } as @convention(block) (String) -> Void)
    set(bridge, "filesChanged", { (paths: [String]) in
      MainActor.assumeIsolated { events.filesChanged(paths) }
    } as @convention(block) ([String]) -> Void)

    return bridge
  }
}

/// The Swift functions JavaScript can call, by id, and the ones that are running.
@MainActor
final class SwiftFunctions {
  weak var runtime: AgentRuntime?
  private var functions: [String: AgentHandler] = [:]
  private var running: [String: Task<Void, Never>] = [:]
  private var count = 0

  /// An id is never used again, so work that already started keeps the code it started with.
  func add(_ function: AgentHandler) -> String {
    count += 1
    let id = "swift-\(count)"
    functions[id] = function
    return id
  }

  func remove(_ id: String) { functions[id] = nil }

  func start(
    _ callID: String, _ id: String, _ call: String, finish: @escaping @MainActor (Result<String, any Error>) -> Void
  ) {
    let pi = PiLink(callID: callID, runtime: runtime)
    running[callID] = Task { @MainActor [functions] in
      let outcome: Result<String, any Error>
      do {
        guard let function = functions[id] else {
          throw AgentError(.failed, "There is no Swift function \(id)")
        }
        // JavaScript can make this call while a commit's code asks it something. It is not part of the commit.
        outcome = .success(try await PiLink.$commit.withValue(nil) { try await function.run(call, pi) })
      } catch {
        outcome = .failure(error)
      }
      // A stopped call has no one waiting for it, and its context may be gone.
      guard running.removeValue(forKey: callID) != nil, !Task.isCancelled else {
        return
      }
      finish(outcome)
    }
  }

  func cancel(_ callID: String) {
    running.removeValue(forKey: callID)?.cancel()
  }

  func cancelAll() {
    for id in Array(running.keys) {
      cancel(id)
    }
  }
}
