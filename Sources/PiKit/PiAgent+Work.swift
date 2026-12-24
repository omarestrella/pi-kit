import Foundation

/// What the app can do beside sending prompts: change conversations, run
/// tasks, and read and change what the agent keeps.
public extension PiAgent {
  // MARK: Conversations

  func configure(_ settings: ConversationSettings, conversationID: String) async throws {
    try await pi.tell("configure", ["conversation": .string(conversationID), "settings": .encoding(settings)])
  }

  /// How the conversation's agent is set up now.
  func state(conversationID: String) async throws -> AgentState {
    try await pi.ask("agent", ["conversation": .string(conversationID)])
  }

  /// Starts the conversation `newID` with this one's history, up to and with
  /// the entry `entryID`, or all of it.
  func fork(conversationID: String, to newID: String, at entryID: Int? = nil) async throws {
    var fork: [String: JSONValue] = ["conversation": .string(conversationID), "to": .string(newID)]
    fork["at"] = entryID.map(JSONValue.int)
    try await pi.tell("fork", fork)
  }

  /// Lets the model forget the messages so far. It reads `handoff` first
  /// instead. The transcript stays.
  func reset(conversationID: String, handoff: String? = nil) async throws {
    var reset: [String: JSONValue] = ["conversation": .string(conversationID)]
    reset["handoff"] = handoff.map(JSONValue.string)
    try await pi.tell("reset", reset)
  }

  /// Replaces older messages with a summary now, and waits for it. `false`
  /// means there was nothing to summarize.
  @discardableResult
  func compact(conversationID: String, instructions: String? = nil) async throws -> Bool {
    var compaction: [String: JSONValue] = ["conversation": .string(conversationID)]
    compaction["instructions"] = instructions.map(JSONValue.string)
    return try await pi.ask("compact", compaction)
  }

  /// Goes on with a run that failed or was stopped, without a new prompt.
  /// Returns a submission id for `answer(toSubmission:)`.
  @discardableResult
  func continueRun(conversationID: String) async throws -> Int {
    try await pi.ask("continueRun", ["conversation": .string(conversationID)])
  }

  /// Waits for the answer to a prompt that `submit` sent.
  func answer(toSubmission submissionID: Int) async throws -> AgentAnswer {
    try await pi.ask("settlement", ["id": .int(submissionID)])
  }

  /// Adds an entry of the app's own to the history, which the transcript
  /// shows. With `text`, the model reads that as a message.
  func append(kind: String, data: JSONValue? = nil, text: String? = nil, conversationID: String) async throws {
    var entry: [String: JSONValue] = ["conversation": .string(conversationID), "kind": .string(kind)]
    entry["data"] = data
    entry["text"] = text.map(JSONValue.string)
    try await pi.tell("append", entry)
  }

  /// The history. `from` and `to` are entry ids, both included.
  func entries(
    conversationID: String, from: Int? = nil, to: Int? = nil, newestFirst: Bool = false, limit: Int = 100
  ) async throws -> [AgentEntry] {
    try await pi.entries(in: conversationID, from: from, to: to, newestFirst: newestFirst, limit: limit)
  }

  /// The messages the model would read next, in pi-ai's format.
  func messages(conversationID: String) async throws -> [JSONValue] {
    try await pi.ask("messages", ["conversation": .string(conversationID)])
  }

  /// What one conversation used, or all of them.
  func usage(conversationID: String? = nil) async throws -> AgentUsage {
    try await pi.ask("usage", conversationID.map { ["conversation": .string($0)] } ?? [:])
  }

  // MARK: Tasks

  /// Starts a task of an installed extension. Unless it runs in the
  /// background, the conversation is busy until it ends and `stop` stops it.
  func start<Work: AgentTask>(
    _ task: Work.Type, _ input: Work.Input, conversationID: String, inBackground: Bool = false
  ) async throws -> StartedTask<Work.Output> {
    StartedTask(id: try await pi.ask("startTask", [
      "conversation": .string(conversationID), "task": .string(Work.name), "input": .encoding(input),
      "background": .bool(inBackground),
    ]))
  }

  /// Waits for a task to end.
  func outcome<Output>(of task: StartedTask<Output>) async throws -> TaskOutcome<Output> {
    try await pi.outcome(of: task)
  }

  func stop(_ task: StartedTask<some Codable>) async throws {
    try await pi.tell("stopTask", ["id": .int(task.id)])
  }

  /// Everything that has not ended, Pi's own tasks included.
  func tasks() async throws -> [LiveTask] { try await pi.ask("tasks", [:]) }

  /// Sends a signal to the tool, task or hook that waits for it.
  @discardableResult
  func send<Value>(
    _ signal: AgentSignal<Value>, _ value: Value, key: String, to taskID: Int
  ) async throws -> AgentSignal<Value>.Delivery {
    try await pi.ask("sendSignal", signal.sending(value, key: key, to: taskID))
  }

  // MARK: Documents

  /// A document of the conversation needs its id.
  func value<Value>(of document: AgentDocument<Value>, conversationID: String? = nil) async throws -> Value {
    try await pi.value(of: document, in: conversationID)
  }

  /// The document's value now, then after each change. Changes in quick
  /// succession can arrive as one.
  func values<Value>(of document: AgentDocument<Value>, conversationID: String? = nil) -> AsyncThrowingStream<Value, any Error> {
    let (stream, continuation) = AsyncThrowingStream<Value, any Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let pi = pi
    let functions = runtime.functions
    let handler = functions.add(AgentHandler { (value: Value, _: AgentContext) -> JSONValue in
      continuation.yield(value)
      return .null
    })
    let watch = Task { @MainActor () -> Int? in
      do {
        var place = try document.place(in: conversationID)
        place["handler"] = .string(handler)
        return try await pi.ask("watchValue", place)
      } catch {
        continuation.finish(throwing: error)
        return nil
      }
    }
    continuation.onTermination = { _ in
      Task { @MainActor in
        functions.remove(handler)
        if let id = await watch.value {
          try? await pi.tell("stopWatching", ["id": .int(id)])
        }
      }
    }
    return stream
  }

  /// Changes documents, adds entries and starts tasks, all together or not at all.
  func commit<Value>(
    conversationID: String? = nil, _ change: @escaping @MainActor (AgentCommit) async throws -> Value
  ) async throws -> Value {
    try await pi.commit(in: conversationID, change)
  }

  func update<Value>(
    _ document: AgentDocument<Value>, conversationID: String? = nil,
    _ change: @escaping @MainActor (inout Value) throws -> Void
  ) async throws {
    try await commit(conversationID: conversationID) { try await $0.update(document, change) }
  }

  // MARK: Setup

  /// Adds an extension, or replaces the one of the same name. Calls and tasks
  /// that already run keep the code they started with until their next step.
  func install(_ agentExtension: AgentExtension) async throws {
    try await send("install", ["extension": agentExtension.definition(runtime.functions)])
  }

  func uninstall(extensionNamed name: String) async throws {
    try await send("uninstall", ["name": name])
  }

  /// Replaces all settings, from the next step of the agent on.
  func change(settings: AgentSettings) async throws {
    try await send("settings", ["settings": Self.json(settings)])
  }

  private var pi: PiLink { PiLink(callID: nil, runtime: runtime) }
}
