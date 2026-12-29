import Foundation
import JavaScriptCore

/// The JavaScriptCore context Pi runs in, on the main actor. Models, registries
/// and harnesses are made in one, and an app needs only one.
@MainActor
public final class PiRuntime {
  let host: ScriptHost
  let entry: JSValue
  let functions = SwiftFunctions()
  private let log: (String) -> Void
  // What JavaScript uses of Swift's objects, by their ids.
  private var catalogs: [Int: Catalog] = [:]
  private var folders: [Int: (bridge: JSValue, onChange: @MainActor ([String]) -> Void)] = [:]
  private var databases: [Int: (bridge: JSValue, database: AgentDatabase)] = [:]
  private var lastID = 0

  private struct Catalog {
    var providers: [ModelProvider]
    var credentials: AgentCredentials
  }

  public init(log: @escaping (String) -> Void = { _ in }) throws {
    self.log = log
    host = try ScriptHost(log: log)

    guard
      let url = Bundle.module.url(forResource: "pi-kit", withExtension: "js"),
      let source = try? String(contentsOf: url, encoding: .utf8)
    else {
      throw AgentError(.failed, "PiKit's bundle is missing")
    }

    try host.evaluate(source, url: url)
    entry = host.context.objectForKeyedSubscript("piKit")
    functions.runtime = self
    host.context.setObject(bridge(), forKeyedSubscript: "__piKitNativeRaw" as NSString)
    host.context.evaluateScript(Self.prelude)
  }

  isolated deinit { close() }

  func close() {
    functions.cancelAll()
    host.close()
    databases.values.forEach { $0.database.close() }
  }

  // MARK: Questions

  /// `src/index.ts` answers these.
  struct Question: Encodable {
    var call: String?
    var harness: Int?
    var op: String
    var args: [String: JSONValue]

    func json() throws -> String {
      let encoder = JSONEncoder()
      // The same tools are the same text every time, which keeps prompts cacheable.
      encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
      return String(decoding: try encoder.encode(self), as: UTF8.self)
    }
  }

  func ask<Reply: Decodable>(_ question: Question) async throws -> Reply {
    try Self.answer(try await host.call(entry, "ask", question.json()))
  }

  func ask<Reply: Decodable>(_ operation: String, _ arguments: [String: JSONValue]) async throws -> Reply {
    try await ask(Question(op: operation, args: arguments))
  }

  func tell(_ operation: String, _ arguments: [String: JSONValue]) async throws {
    let _: JSONValue = try await ask(operation, arguments)
  }

  /// Asks for something that needs no waiting.
  @discardableResult
  func run<Reply: Decodable>(
    _ operation: String, _ arguments: [String: JSONValue] = [:], harness: Int? = nil
  ) throws -> Reply {
    let question = Question(harness: harness, op: operation, args: arguments)
    return try Self.answer(try host.run(entry, "run", question.json()))
  }

  func run(_ operation: String, _ arguments: [String: JSONValue] = [:], harness: Int? = nil) throws {
    let _: JSONValue = try run(operation, arguments, harness: harness)
  }

  private static func answer<Reply: Decodable>(_ text: String) throws -> Reply {
    try JSONDecoder().decode(Outcome<Reply>.self, from: Data(text.utf8)).result.get()
  }

  private struct Outcome<Value: Decodable>: Decodable {
    let result: Result<Value, AgentError>

    private enum CodingKeys: String, CodingKey { case ok, value, code, message }

    init(from decoder: Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      result = if try container.decode(Bool.self, forKey: .ok) {
        .success(try container.decode(Value.self, forKey: .value))
      } else {
        .failure(AgentError(
          try container.decode(AgentError.Code.self, forKey: .code),
          try container.decode(String.self, forKey: .message)
        ))
      }
    }
  }

  // MARK: Swift's objects

  func nextID() -> Int {
    lastID += 1
    return lastID
  }

  func add(_ providers: [ModelProvider], _ credentials: AgentCredentials) -> Int {
    let id = nextID()
    catalogs[id] = Catalog(providers: providers, credentials: credentials)
    return id
  }

  func removeModels(_ id: Int) {
    catalogs[id] = nil
    try? run("removeModels", ["id": .int(id)])
  }

  func removeRegistry(_ id: Int) { try? run("removeRegistry", ["id": .int(id)]) }

  func add(_ environment: FolderEnvironment) -> Int {
    let id = nextID()
    folders[id] = (Self.bridge(FolderFiles(root: environment.url), in: host.context), environment.onChange)
    return id
  }

  func removeEnvironment(_ id: Int) { folders[id] = nil }

  func addDatabase(at url: URL) throws -> Int {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let id = nextID()
    let database = try AgentDatabase(url: url)
    databases[id] = (Self.bridge(database, in: host.context), database)
    return id
  }

  func removeDatabase(_ id: Int) { databases.removeValue(forKey: id)?.database.close() }

  // MARK: The bridge

  /// Turns the raw bridge's callback functions into promise-returning ones.
  private static let prelude = """
  (() => {
    const raw = globalThis.__piKitNativeRaw;
    const promised = (call) => (...args) =>
      new Promise((resolve, reject) => call(...args, resolve, reject));

    globalThis.__piKitNative = {
      ...raw,
      refreshCredential: promised(raw.refreshCredential),
      runHandler: promised(raw.runHandler),
    };
  })();
  """

  private static func result(_ work: () throws -> Any) -> NSDictionary {
    do {
      return ["ok": true, "value": try work()]
    } catch let failure as FolderFiles.Failure {
      return ["ok": false, "code": failure.code, "message": failure.message]
    } catch {
      return ["ok": false, "code": "unknown", "message": error.localizedDescription]
    }
  }

  private static func object(_ members: [String: Any], in context: JSContext) -> JSValue {
    let object = JSValue(newObjectIn: context)!
    for (name, member) in members {
      object.setObject(member, forKeyedSubscript: name as NSString)
    }
    return object
  }

  private static func bridge(_ files: FolderFiles, in context: JSContext) -> JSValue {
    object([
      "info": { (path: String) in result { try files.info(path) } } as @convention(block) (String) -> NSDictionary,
      "list": { (path: String) in result { try files.list(path) } } as @convention(block) (String) -> NSDictionary,
      "readText": { (path: String) in
        result { try files.readText(path) }
      } as @convention(block) (String) -> NSDictionary,
      "readBase64": { (path: String) in
        result { try files.read(path).base64EncodedString() }
      } as @convention(block) (String) -> NSDictionary,
      "writeText": { (path: String, text: String) in
        result { try files.write(path, Data(text.utf8)); return NSNull() }
      } as @convention(block) (String, String) -> NSDictionary,
      "writeBase64": { (path: String, base64: String) in
        result {
          guard let data = Data(base64Encoded: base64) else {
            throw FolderFiles.Failure(code: "invalid", message: "Invalid base64 content")
          }
          try files.write(path, data)
          return NSNull()
        }
      } as @convention(block) (String, String) -> NSDictionary,
      "createDir": { (path: String, recursive: Bool) in
        result { try files.createDirectory(path, recursive: recursive); return NSNull() }
      } as @convention(block) (String, Bool) -> NSDictionary,
      "remove": { (path: String, recursive: Bool) in
        result { try files.remove(path, recursive: recursive); return NSNull() }
      } as @convention(block) (String, Bool) -> NSDictionary,
      "rename": { (from: String, to: String) in
        result { try files.rename(from, to); return NSNull() }
      } as @convention(block) (String, String) -> NSDictionary,
    ], in: context)
  }

  private static func bridge(_ database: AgentDatabase, in context: JSContext) -> JSValue {
    object([
      "rows": { (sql: String, parameters: [Any]) in
        result { try database.rows(sql, parameters) }
      } as @convention(block) (String, [Any]) -> NSDictionary,
      "close": { database.close() } as @convention(block) () -> Void,
    ], in: context)
  }

  private func bridge() -> JSValue {
    Self.object([
      "files": { [weak self] (id: Int) in
        MainActor.assumeIsolated { self?.folders[id]?.bridge }
      } as @convention(block) (Int) -> JSValue?,
      "filesChanged": { [weak self] (id: Int, paths: [String]) in
        MainActor.assumeIsolated { self?.folders[id]?.onChange(paths) }
      } as @convention(block) (Int, [String]) -> Void,
      "database": { [weak self] (id: Int) in
        MainActor.assumeIsolated { self?.databases[id]?.bridge }
      } as @convention(block) (Int) -> JSValue?,
      "credential": { [weak self] (id: Int, provider: String) -> Any in
        MainActor.assumeIsolated { self?.catalogs[id]?.credentials.credential(for: provider) } ?? NSNull()
      } as @convention(block) (Int, String) -> Any,
      "saveCredential": { [weak self] (id: Int, provider: String, credential: JSValue) in
        let value = credential.isNull || credential.isUndefined ? nil : credential.toString()
        MainActor.assumeIsolated { self?.catalogs[id]?.credentials.saveCredential(value, for: provider) }
      } as @convention(block) (Int, String, JSValue) -> Void,
      "refreshCredential": { [weak self] (id: Int, provider: String, resolve: JSValue, reject: JSValue) in
        MainActor.assumeIsolated {
          let credentials = self?.catalogs[id]?.credentials
          _ = Task { @MainActor in
            do {
              guard let credentials else {
                throw AgentError(.failed, "The models are closed")
              }
              resolve.call(withArguments: [try await credentials.refreshCredential(for: provider)])
            } catch {
              Self.reject(reject, error)
            }
          }
        }
      } as @convention(block) (Int, String, JSValue, JSValue) -> Void,
      "providerModels": { [weak self] (id: Int, provider: String) -> String in
        MainActor.assumeIsolated {
          let models = self?.catalogs[id]?.providers.first { $0.id == provider }?.models() ?? []
          do {
            return String(decoding: try JSONEncoder().encode(models), as: UTF8.self)
          } catch {
            self?.log("[error] The models of \(provider) did not encode: \(error)")
            return "[]"
          }
        }
      } as @convention(block) (Int, String) -> String,
      "runHandler": { [weak self] (callID: String, id: String, call: String, resolve: JSValue, reject: JSValue) in
        MainActor.assumeIsolated {
          self?.functions.start(callID, id, call) { outcome in
            switch outcome {
            case .success(let reply): resolve.call(withArguments: [reply])
            case .failure(let error): Self.reject(reject, error)
            }
          }
        }
      } as @convention(block) (String, String, String, JSValue, JSValue) -> Void,
      "cancelCall": { [weak self] (id: String) in
        MainActor.assumeIsolated { self?.functions.cancel(id) }
      } as @convention(block) (String) -> Void,
    ], in: host.context)
  }

  private static func reject(_ reject: JSValue, _ error: any Error) {
    let failure = JSValue(newErrorFromMessage: error.localizedDescription, in: reject.context)
    reject.call(withArguments: [failure as Any])
  }
}

/// The Swift functions JavaScript can call, by id, and the ones that are running.
@MainActor
final class SwiftFunctions {
  weak var runtime: PiRuntime?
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
    let pi = PiLink(.call(callID), runtime: runtime)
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
