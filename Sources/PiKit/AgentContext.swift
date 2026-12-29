import Foundation

/// Where a prompt section, hook, tool or task runs, and what it can ask Pi.
///
/// A context works only while the function it was given to runs.
@MainActor
public class AgentContext {
  public let conversationID: ConversationID
  let origin: CallOrigin
  let pi: PiLink

  required init(origin: CallOrigin, pi: PiLink) {
    conversationID = origin.conversationID ?? ConversationID(rawValue: 0)
    self.origin = origin
    self.pi = pi
  }

  /// The saved value of a document: of this conversation or task, unless you name another conversation.
  public func value<Value>(
    of document: AgentDocument<Value>, in conversationID: ConversationID? = nil
  ) async throws -> Value {
    try await pi.value(of: document, in: conversationID)
  }

  /// The conversation's history. `from` and `to` are entry ids, both included.
  public func entries(
    from: Int? = nil, to: Int? = nil, newestFirst: Bool = false, limit: Int = 100
  ) async throws -> [AgentEntry] {
    try await pi.entries(in: nil, from: from, to: to, newestFirst: newestFirst, limit: limit)
  }

  /// The conversation's model, tools and instructions.
  public func agent() async throws -> AgentState { try await pi.ask("agent", [:]) }
}

/// What a hook can use. Its memos and signals are those of the work that asked it.
public class HookContext: AgentContext {
  /// The durable task this code runs in, which signals are sent to.
  public var taskID: Int { origin.taskID ?? 0 }

  /// The value remembered under `name`, or `value`, which is remembered from
  /// now on. Work that runs again after a restart gets the first value.
  public func memo<Value: Codable>(_ name: String, _ value: Value) async throws -> Value {
    try await pi.ask("memo", ["name": .string(name), "value": .encoding(value)])
  }

  public func memo<Value: Codable>(_ name: String, as type: Value.Type = Value.self) async throws -> Value? {
    try await pi.ask("memo", ["name": .string(name)])
  }

  /// What was sent to this task under `key`, or `nil` when nothing was yet, or
  /// when the wait for it ran out.
  public func signal<Value>(_ signal: AgentSignal<Value>, key: String) async throws -> Value? {
    let state: SignalState<Value>? = try await pi.ask(
      "signal", ["signal": .string(signal.name), "key": .string(key)]
    )
    return state?.value
  }

  private struct SignalState<Value: Decodable>: Decodable { var value: Value? }
}

/// What a running tool or task can do beyond reading.
public class WorkContext: HookContext {
  /// Changes documents, adds entries and starts tasks, all together or not at
  /// all. When this work was stopped meanwhile, nothing is stored.
  public func commit<Value>(_ change: @escaping @MainActor (AgentCommit) async throws -> Value) async throws -> Value {
    try await pi.commit(in: nil, change)
  }

  /// Changes one document.
  public func update<Value>(
    _ document: AgentDocument<Value>, _ change: @escaping @MainActor (inout Value) throws -> Void
  ) async throws {
    try await commit { try await $0.update(document, change) }
  }

  /// Starts a task that belongs to this work: it ends before this work does,
  /// and stops with it. Starting it again with the same `key`, such as after a
  /// restart, returns the one that is there. A background task belongs to the
  /// conversation instead, and nothing waits for it.
  public func start<Work: AgentTask>(
    _ task: Work.Type, _ input: Work.Input, key: String, inBackground: Bool = false
  ) async throws -> StartedTask<Work.Output> {
    StartedTask(id: try await pi.ask("startTask", [
      "key": .string(key), "task": .string(Work.name), "input": .encoding(input), "background": .bool(inBackground),
    ]))
  }

  /// Waits for a task to end. To wait without staying in memory, return
  /// `.wait(.tasks([task]))` first.
  public func outcome<Output>(of task: StartedTask<Output>) async throws -> TaskOutcome<Output> {
    try await pi.outcome(of: task)
  }

  public func stop(_ task: StartedTask<some Codable>) async throws {
    try await pi.tell("stopTask", ["id": .int(task.id)])
  }

  /// A conversation this work talks to itself, such as with a second agent. It
  /// starts with this conversation's model and extensions, but none of its
  /// messages, and the same `name` is the same conversation after a restart.
  /// Unless `settings` say otherwise it has every tool, this one included, and
  /// the extensions' hooks run in it too. Give each submission a request id:
  /// submitting it again after a restart waits for the first one's answer.
  public func conversation(
    _ name: String, settings: ConversationSettings = ConversationSettings()
  ) async throws -> Conversation {
    let id: ConversationID = try await pi.ask(
      "openConversation", ["name": .string(name), "settings": .encoding(settings)]
    )
    return Conversation(id: id, pi: pi)
  }
}

/// What a tool can use while it runs.
public final class ToolContext: WorkContext {
  /// A context without a harness, to call a tool's `run` in a test. Asking it
  /// for anything throws.
  public static func detached(conversationID: ConversationID = ConversationID(rawValue: 1)) -> ToolContext {
    ToolContext(origin: CallOrigin(conversationID: conversationID), pi: PiLink(.harness(0), runtime: nil))
  }

  public enum Severity: String, Sendable { case info, warn, error }

  /// The id of the model's call.
  public var callID: String { origin.callID ?? "" }

  /// Why the tool runs again after it returned a wait, or `nil` the first time.
  public var wake: AgentWake? { origin.wake }

  /// What the tool kept when it returned a wait.
  public func checkpoint<Value: Decodable>(as type: Value.Type = Value.self) throws -> Value? {
    try origin.checkpoint.map { try JSONDecoder().decode(Value.self, from: JSONEncoder().encode($0)) }
  }

  /// Adds to the output people see while the tool runs. A result without
  /// content has this output instead.
  public func output(_ text: String) { pi.post("output", ["text": .string(text)]) }

  /// Shows `details` in the transcript before the result is there.
  public func show(details: some Encodable) async throws {
    try await pi.tell("details", ["value": .encoding(details)])
  }

  /// Adds a note the model reads after the result.
  public func remark(_ message: String, _ severity: Severity = .info) {
    pi.post("remark", ["message": .string(message), "severity": .string(severity.rawValue)])
  }

  /// Runs another tool and waits for it, with the hooks and checks a call of
  /// the model has. With a `key`, a call that already ended is not made again
  /// after a restart.
  public func call(_ tool: String, _ arguments: JSONValue = [:], key: String? = nil) async throws -> NestedResult {
    var call: [String: JSONValue] = ["name": .string(tool), "arguments": arguments]
    call["key"] = key.map(JSONValue.string)
    return try await pi.ask("callTool", call)
  }

  public struct NestedResult: Decodable, Sendable {
    public let isError: Bool
    /// The tool's structured value, or else its output: text for a single text.
    public let value: JSONValue?
    public let details: JSONValue?
    /// What went wrong, and other notes.
    public let remarks: [String]
  }
}

/// What a step of a task can use.
public final class TaskContext: WorkContext {
  /// Why the task goes on after a wait, or `nil` when it did not wait.
  public var wake: AgentWake? { origin.wake }
}

/// How a conversation's agent is set up.
public struct AgentState: Decodable, Equatable, Sendable {
  public struct Model: Codable, Equatable, Sendable {
    public var provider: String
    public var id: String

    public init(provider: String, id: String) {
      self.provider = provider
      self.id = id
    }

    private enum CodingKeys: String, CodingKey { case provider, id = "modelId" }
  }

  public let model: Model?
  public let reasoning: String
  /// The tools the model is offered.
  public let tools: [String]
  public let extensions: [String]
  public let instructions: String?
  public let maxTurns: Int?
}

/// What a tool or task waited for that came.
public enum AgentWake: Decodable, Equatable, Sendable {
  /// The time it waited until.
  case time
  /// The time came before any of the signals.
  case expired
  /// Read the value with `signal(_:key:)`.
  case signal(String, key: String)
  /// The tasks that ended.
  case tasks([Int])

  private enum CodingKeys: String, CodingKey { case reason, signal, key, ended }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self = switch try container.decode(String.self, forKey: .reason) {
    case "time": .time
    case "expired": .expired
    case "signal":
      .signal(try container.decode(String.self, forKey: .signal), key: try container.decode(String.self, forKey: .key))
    default: .tasks(try container.decode([Int].self, forKey: .ended))
    }
  }
}

/// What a tool, task or hook waits for. The wait is saved: nothing runs
/// meanwhile, and it goes on after the app was closed.
public struct AgentWait: Codable, Equatable, Sendable {
  public enum Policy: String, Codable, Sendable {
    /// Every task ended, whatever came of it.
    case all = "allSettled"
    /// Every task ended, or one of them failed.
    case untilFailure = "failFast"
    /// One of them ended.
    case any
  }

  struct Signal: Codable, Equatable {
    var signal: String
    var key: String
  }

  enum Kind: String, Codable { case sleep, wait }

  let kind: Kind
  /// Milliseconds since 1970.
  var until: Double?
  var signals: [Signal]?
  var on: [Int]?
  var policy: Policy?

  public static func until(_ date: Date) -> AgentWait {
    AgentWait(kind: .sleep, until: milliseconds(date))
  }

  /// Until the signal was sent under `key`, or until a time if that comes
  /// first. A key takes one value, so use a new one for each wait.
  public static func signal(_ signal: AgentSignal<some Codable>, key: String, until date: Date? = nil) -> AgentWait {
    AgentWait(kind: .sleep, until: date.map(milliseconds), signals: [Signal(signal: signal.name, key: key)])
  }

  /// Until one of two waits for signals or times ends.
  public func or(_ other: AgentWait) -> AgentWait {
    precondition(kind == .sleep && other.kind == .sleep, "Only waits for signals and times combine")
    let times = [until, other.until].compactMap { $0 }
    return AgentWait(kind: .sleep, until: times.min(), signals: (signals ?? []) + (other.signals ?? []))
  }

  /// Until tasks end which the waiting tool or task started itself.
  public static func tasks(_ tasks: [StartedTask<some Codable>], _ policy: Policy = .all) -> AgentWait {
    AgentWait(kind: .wait, on: tasks.map(\.id), policy: policy)
  }

  private static func milliseconds(_ date: Date) -> Double {
    (date.timeIntervalSince1970 * 1000).rounded(.up)
  }
}

// MARK: - The bridge

/// Where a call from JavaScript comes from.
struct CallOrigin: Decodable {
  var conversationID: ConversationID?
  var taskID: Int?
  var callID: String?
  var wake: AgentWake?
  var checkpoint: JSONValue?
}

/// Asks Pi, on behalf of one call it made to Swift, or of the app.
@MainActor
struct PiLink {
  enum Source {
    case call(String)
    case harness(Int)
  }

  /// Set in a commit's own code. Pi does nothing else until the commit ends,
  /// so waiting for anything but the commit would never end.
  @TaskLocal static var commit: String?

  let source: Source
  weak var runtime: PiRuntime?

  init(_ source: Source, runtime: PiRuntime?) {
    self.source = source
    self.runtime = runtime
  }

  private var callID: String? { if case .call(let id) = source { id } else { nil } }

  private func question(_ operation: String, _ arguments: [String: JSONValue]) -> PiRuntime.Question {
    switch source {
    case .call(let id): PiRuntime.Question(call: id, op: operation, args: arguments)
    case .harness(let id): PiRuntime.Question(harness: id, op: operation, args: arguments)
    }
  }

  func ask<Reply: Decodable>(_ operation: String, _ arguments: [String: JSONValue] = [:]) async throws -> Reply {
    if let commit = Self.commit, commit != callID {
      throw AgentError(.failed, "Inside a commit, only the commit can be used")
    }
    guard let runtime else {
      throw AgentError(.failed, "The harness is closed")
    }
    return try await runtime.ask(question(operation, arguments))
  }

  /// Asks for something whose answer does not matter, but its failure does.
  func tell(_ operation: String, _ arguments: [String: JSONValue] = [:]) async throws {
    let _: JSONValue = try await ask(operation, arguments)
  }

  /// Asks without waiting. Posts keep their order.
  func post(_ operation: String, _ arguments: [String: JSONValue]) {
    guard let runtime, let question = try? question(operation, arguments).json() else { return }
    runtime.host.send(runtime.entry, "ask", question)
  }

  /// Watches something, and turns each change into a value. Only the newest value waits for a slow reader.
  func follow<Change: Decodable, Value>(
    _ operation: String, _ arguments: @escaping @MainActor () throws -> [String: JSONValue],
    _ value: @escaping @MainActor (Change) -> Value
  ) -> AsyncThrowingStream<Value, any Error> {
    let (stream, continuation) = AsyncThrowingStream<Value, any Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
    guard let functions = runtime?.functions else {
      continuation.finish(throwing: AgentError(.failed, "The harness is closed"))
      return stream
    }
    let handler = functions.add(AgentHandler { (event: Followed<Change>, _: AgentContext) -> JSONValue in
      if let change = event.value {
        continuation.yield(value(change))
      } else {
        continuation.finish()
      }
      return .null
    })
    let watch = Task { @MainActor () -> Int? in
      do {
        return try await ask(operation, try arguments().merging(["handler": .string(handler)]) { _, new in new })
      } catch {
        continuation.finish(throwing: error)
        return nil
      }
    }
    continuation.onTermination = { _ in
      Task { @MainActor in
        if let id = await watch.value {
          try? await tell("stopWatching", ["id": .int(id)])
        }
        functions.remove(handler)
      }
    }
    return stream
  }

  /// Without a value, the harness closed.
  private struct Followed<Change: Decodable>: Decodable { var value: Change? }

  func value<Value>(of document: AgentDocument<Value>, in conversationID: ConversationID?) async throws -> Value {
    let stored: AgentDocument<Value>.Stored? = try await ask("value", document.place(in: conversationID))
    return stored?.value ?? document.initial
  }

  func entries(
    in conversationID: ConversationID?, from: Int?, to: Int?, newestFirst: Bool, limit: Int
  ) async throws -> [AgentEntry] {
    var query: [String: JSONValue] = ["newestFirst": .bool(newestFirst), "limit": .int(limit)]
    query["conversation"] = conversationID.map { .int($0.rawValue) }
    query["from"] = from.map(JSONValue.int)
    query["to"] = to.map(JSONValue.int)
    return try await ask("entries", query)
  }

  func outcome<Output>(of task: StartedTask<Output>) async throws -> TaskOutcome<Output> {
    try await ask("taskOutcome", ["id": .int(task.id)])
  }

  func commit<Value>(
    in conversationID: ConversationID?, _ change: @escaping @MainActor (AgentCommit) async throws -> Value
  ) async throws -> Value {
    guard let runtime else {
      throw AgentError(.failed, "The harness is closed")
    }
    var result: Result<Value, any Error>?
    let handler = runtime.functions.add(AgentHandler { _, pi in
      do {
        result = .success(try await Self.$commit.withValue(pi.callID) { try await change(AgentCommit(pi: pi, owner: self)) })
        return "null"
      } catch {
        result = .failure(error)
        throw error
      }
    })
    defer { runtime.functions.remove(handler) }
    var arguments: [String: JSONValue] = ["handler": .string(handler)]
    arguments["conversation"] = conversationID.map { .int($0.rawValue) }
    do {
      try await tell("commit", arguments)
    } catch {
      // What the app's own code threw says more than Pi's account of it.
      if case .failure(let own)? = result { throw own }
      throw error
    }
    guard let result else {
      throw AgentError(.failed, "The commit did not run")
    }
    return try result.get()
  }
}

/// A Swift function JavaScript calls with JSON, and which answers with JSON.
struct AgentHandler {
  let run: @MainActor (_ call: String, _ pi: PiLink) async throws -> String

  init(_ run: @escaping @MainActor (_ call: String, _ pi: PiLink) async throws -> String) {
    self.run = run
  }

  init<Event: Decodable, Context: AgentContext, Reply: Encodable>(
    _ body: @escaping @MainActor (Event, Context) async throws -> Reply
  ) {
    run = { text, pi in
      let call = try JSONDecoder().decode(Call<Event>.self, from: Data(text.utf8))
      let reply = try await body(call.event, Context(origin: call.context, pi: pi))
      let encoder = JSONEncoder()
      // The same reply is the same text every time, which keeps prompts cacheable.
      encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
      return String(decoding: try encoder.encode(reply), as: UTF8.self)
    }
  }

  private struct Call<Event: Decodable>: Decodable {
    var event: Event
    var context: CallOrigin
  }
}

extension JSONValue {
  static func int(_ value: Int) -> JSONValue { .integer(Int64(value)) }

  static func encoding(_ value: some Encodable) throws -> JSONValue {
    try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(value))
  }
}
