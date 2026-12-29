import Foundation

/// A value the app keeps in a harness's storage, such as a score or a plan.
///
///     static let score = AgentDocument("score", in: .conversation, initial: 0)
///
/// Hooks, sections, tools, tasks and the app read it with `value(of:)` and
/// change it in a commit. The name and scope find it again after a restart, so
/// change neither once it is in use.
public struct AgentDocument<Value: Codable & Sendable>: Sendable {
  let name: String
  let scope: AgentDocumentScope
  let initial: Value
  let isCopiedToForks: Bool

  /// With `isCopiedToForks`, a fork of a conversation starts with its value
  /// instead of the initial one.
  public init(_ name: String, in scope: AgentDocumentScope, initial: Value, isCopiedToForks: Bool = false) {
    self.name = name
    self.scope = scope
    self.initial = initial
    self.isCopiedToForks = isCopiedToForks
  }

  /// What Pi stores, which has to be an object.
  struct Stored: Decodable { var value: Value }

  func place(in conversationID: ConversationID?) throws -> [String: JSONValue] {
    var place: [String: JSONValue] = ["document": .object([
      "name": .string(name), "scope": .string(scope.rawValue), "initial": try .encoding(initial),
      "copiedToForks": .bool(isCopiedToForks),
    ])]
    place["conversation"] = conversationID.map { .int($0.rawValue) }
    return place
  }
}

public enum AgentDocumentScope: String, Sendable {
  /// One value for the whole harness.
  case harness = "session"
  /// One for each conversation.
  case conversation
  /// One for each running tool or task, gone when it ends.
  case task
}

/// A message to one waiting tool, task or hook, such as the person's approval.
///
/// Return an `AgentWait.signal` with a key to wait for it, and send it with the
/// same key and the waiting context's `taskID`.
public struct AgentSignal<Value: Codable & Sendable>: Sendable {
  let name: String

  /// The name has no `/`.
  public init(_ name: String) { self.name = name }

  /// What came of sending one.
  public enum Delivery: String, Decodable, Sendable {
    case delivered
    /// The key already had a value, which stays.
    case duplicate
    case invalid
    /// The task ended, was stopped, or its wait ran out.
    case closed
    case notFound = "not_found"
  }
}

/// One change to a harness's storage, stored as a whole when the closure returns.
///
/// Pi does nothing else meanwhile, so keep it short, and use only the commit
/// inside it: anything else throws. It takes one submission or one signal,
/// which has to come before entries, tasks and new conversations. Documents can
/// come at any point.
@MainActor
public struct AgentCommit {
  let pi: PiLink
  /// What made the commit, which goes on after it.
  let owner: PiLink

  public func value<Value>(
    of document: AgentDocument<Value>, in conversationID: ConversationID? = nil
  ) async throws -> Value {
    try await pi.value(of: document, in: conversationID)
  }

  public func set<Value>(
    _ document: AgentDocument<Value>, to value: Value, in conversationID: ConversationID? = nil
  ) async throws {
    var place = try document.place(in: conversationID)
    place["value"] = try .encoding(value)
    try await pi.tell("setValue", place)
  }

  public func update<Value>(
    _ document: AgentDocument<Value>, in conversationID: ConversationID? = nil, _ change: (inout Value) throws -> Void
  ) async throws {
    var value = try await value(of: document, in: conversationID)
    try change(&value)
    try await set(document, to: value, in: conversationID)
  }

  /// Deletes the value, which is the initial one again.
  public func remove(_ document: AgentDocument<some Codable>, in conversationID: ConversationID? = nil) async throws {
    try await pi.tell("removeValue", document.place(in: conversationID))
  }

  /// Adds an entry of the app's own to the conversation, which the
  /// model does not read. Returns its id.
  @discardableResult
  public func append(kind: String, data: JSONValue? = nil) async throws -> Int {
    var entry: [String: JSONValue] = ["kind": .string(kind)]
    entry["data"] = data
    return try await pi.ask("append", entry)
  }

  /// Starts a task. In a tool or task it belongs to that, as with `start` there.
  @discardableResult
  public func start<Work: AgentTask>(
    _ task: Work.Type, _ input: Work.Input, inBackground: Bool = false
  ) async throws -> StartedTask<Work.Output> {
    StartedTask(id: try await pi.ask("startTask", [
      "task": .string(Work.name), "input": .encoding(input), "background": .bool(inBackground),
    ]))
  }

  @discardableResult
  public func send<Value>(
    _ signal: AgentSignal<Value>, _ value: Value, key: String, to taskID: Int
  ) async throws -> AgentSignal<Value>.Delivery {
    try await pi.ask("sendSignal", signal.sending(value, key: key, to: taskID))
  }

  /// Hands something to the conversation. Use the submission after the commit.
  @discardableResult
  public func submit(_ draft: SubmissionDraft) async throws -> Submission {
    Submission(id: try await pi.ask("submit", ["submission": .encoding(draft)]), pi: owner)
  }

  /// Creates a conversation. Use its handle after the commit, and its `id` in it.
  public func createConversation(
    _ settings: ConversationSettings = ConversationSettings()
  ) async throws -> Conversation {
    Conversation(id: try await pi.ask("createConversation", ["settings": .encoding(settings)]), pi: owner)
  }
}

extension AgentSignal {
  func sending(_ value: Value, key: String, to taskID: Int) throws -> [String: JSONValue] {
    ["task": .int(taskID), "signal": .string(name), "key": .string(key), "value": try .encoding(value)]
  }
}
