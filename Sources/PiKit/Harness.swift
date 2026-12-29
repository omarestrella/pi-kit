import Foundation

/// The SQLite file a harness keeps its conversations, tasks and documents in.
/// One harness has it open at a time.
public struct SQLiteStorage: Sendable {
  public var url: URL

  public init(_ url: URL) { self.url = url }
}

/// The folder tools work in, which the model sees as `/workspace`. Nothing
/// outside of it can be reached.
public struct FolderEnvironment {
  /// Files the model can read beside the folder's own, such as skills. They
  /// are not written to disk.
  public struct ReadOnlyFolder: Encodable, Sendable {
    /// Where the model finds them, relative to the folder.
    public var path: String
    /// Contents by path inside it.
    public var files: [String: String]

    public init(path: String, files: [String: String]) {
      self.path = path
      self.files = files
    }
  }

  public var url: URL
  public var readOnlyFolder: ReadOnlyFolder?
  /// Names of files and folders the model never sees, such as `.git`.
  public var hiddenNames: Set<String>
  /// Called with the relative paths each change of a tool touched.
  public var onChange: @MainActor ([String]) -> Void

  public init(
    _ url: URL, readOnlyFolder: ReadOnlyFolder? = nil, hiddenNames: Set<String> = [],
    onChange: @escaping @MainActor ([String]) -> Void = { _ in }
  ) {
    self.url = url
    self.readOnlyFolder = readOnlyFolder
    self.hiddenNames = hiddenNames
    self.onChange = onChange
  }
}

/// Pi's harness: it runs conversations and tasks, and saves each step, so they
/// go on after the app was closed.
@MainActor
public final class Harness {
  public let models: Models
  public let registry: Registry
  private let id: Int
  private let runtime: PiRuntime
  private let environment: Int?
  private var isClosed = false

  /// Opens the storage. Unfinished work stays where it was until ``resume()``,
  /// and everything can be read meanwhile.
  ///
  /// `models`, `registry` and the harness share one runtime.
  public static func open(
    _ storage: SQLiteStorage, models: Models, registry: Registry, environment: FolderEnvironment? = nil,
    settings: AgentSettings = AgentSettings()
  ) async throws -> Harness {
    precondition(models.runtime === registry.runtime, "The models and the registry are of two runtimes")
    let runtime = models.runtime
    let harness = Harness(
      id: try runtime.addDatabase(at: storage.url), models: models, registry: registry,
      environment: environment.map(runtime.add)
    )
    var options: [String: JSONValue] = [
      "id": .int(harness.id), "models": .int(models.id), "registry": .int(registry.id),
      "settings": try .encoding(settings),
    ]
    if let environment, let id = harness.environment {
      var folder: [String: JSONValue] = [
        "id": .int(id), "hiddenNames": .array(environment.hiddenNames.sorted().map(JSONValue.string)),
      ]
      folder["readOnlyFolder"] = try environment.readOnlyFolder.map { try .encoding($0) }
      options["environment"] = .object(folder)
    }

    do {
      try await runtime.tell("openHarness", options)
    } catch {
      harness.release()
      throw error
    }
    return harness
  }

  private init(id: Int, models: Models, registry: Registry, environment: Int?) {
    self.id = id
    self.models = models
    self.registry = registry
    self.environment = environment
    runtime = models.runtime
  }

  private var pi: PiLink { PiLink(.harness(id), runtime: runtime) }

  /// Picks up unfinished work. A submission, a signal, a new task, an abort or
  /// ``waitForIdle()`` does too.
  public func resume() throws { try runtime.run("resume", harness: id) }

  /// Stops running tools and closes the storage. Unfinished work goes on when
  /// a harness opens it again.
  public func close() async {
    guard !isClosed else {
      return
    }
    isClosed = true
    try? await pi.tell("close")
    release()
  }

  private func release() {
    isClosed = true
    runtime.removeDatabase(id)
    environment.map(runtime.removeEnvironment)
  }

  // MARK: Conversations

  /// The one conversation every storage has, made when it is first asked for.
  public func root() async throws -> Conversation {
    Conversation(id: try await pi.ask("root"), pi: pi)
  }

  public func createConversation(_ settings: ConversationSettings = ConversationSettings()) async throws -> Conversation {
    Conversation(id: try await pi.ask("createConversation", ["settings": .encoding(settings)]), pi: pi)
  }

  /// A saved conversation, or `nil` when there is none with this id.
  public func conversation(_ id: ConversationID) async throws -> Conversation? {
    try await pi.ask("hasConversation", ["id": .int(id.rawValue)]) ? Conversation(id: id, pi: pi) : nil
  }

  /// A submission by its id, such as one of ``inspect()``.
  public func submission(_ id: Int) -> Submission { Submission(id: id, pi: pi) }

  // MARK: Work

  /// The tasks and submissions that have not ended.
  public func inspect() async throws -> HarnessInspection { try await pi.ask("inspect") }

  /// Waits for a task to end.
  public func outcome<Output>(of task: StartedTask<Output>) async throws -> TaskOutcome<Output> {
    try await pi.outcome(of: task)
  }

  /// Stops one task and leaves the rest of its conversation going.
  public func stop(_ task: StartedTask<some Codable>) async throws { try await stopTask(task.id) }

  public func stopTask(_ id: Int) async throws { try await pi.tell("stopTask", ["id": .int(id)]) }

  /// Sends a signal to the tool, task or hook that waits for it.
  @discardableResult
  public func send<Value>(
    _ signal: AgentSignal<Value>, _ value: Value, key: String, to taskID: Int
  ) async throws -> AgentSignal<Value>.Delivery {
    try await pi.ask("sendSignal", signal.sending(value, key: key, to: taskID))
  }

  /// Waits until no conversation is working. This resumes unfinished work.
  public func waitForIdle() async throws { try await pi.tell("waitForIdle") }

  // MARK: Documents

  /// A document of a conversation needs its id.
  public func value<Value>(
    of document: AgentDocument<Value>, in conversationID: ConversationID? = nil
  ) async throws -> Value {
    try await pi.value(of: document, in: conversationID)
  }

  /// The document's value now, then after each change, until the harness
  /// closes. Changes in quick succession can arrive as one.
  public func values<Value>(
    of document: AgentDocument<Value>, in conversationID: ConversationID? = nil
  ) -> AsyncThrowingStream<Value, any Error> {
    pi.follow("watchValue", { try document.place(in: conversationID) }) { $0 }
  }

  /// Changes documents, creates conversations, adds entries and starts tasks,
  /// all together or not at all.
  public func commit<Value>(
    in conversationID: ConversationID? = nil, _ change: @escaping @MainActor (AgentCommit) async throws -> Value
  ) async throws -> Value {
    try await pi.commit(in: conversationID, change)
  }

  public func update<Value>(
    _ document: AgentDocument<Value>, in conversationID: ConversationID? = nil,
    _ change: @escaping @MainActor (inout Value) throws -> Void
  ) async throws {
    try await commit(in: conversationID) { try await $0.update(document, change) }
  }

  // MARK: Settings

  /// Replaces all settings, from the next step on.
  public func change(settings: AgentSettings) throws {
    try runtime.run("setSettings", ["settings": .encoding(settings)], harness: id)
  }

  /// What all conversations used.
  public func usage() async throws -> AgentUsage { try await pi.ask("usage") }
}

/// The work of a harness that has not ended.
public struct HarnessInspection: Decodable, Equatable, Sendable {
  public struct Submission: Decodable, Equatable, Identifiable, Sendable {
    public let id: Int
    public let conversationID: ConversationID
    public let requestID: String?
    /// Whether it waits for the conversation's current work.
    public let isQueued: Bool
  }

  /// Pi's own tasks included.
  public let tasks: [LiveTask]
  public let submissions: [Submission]
}
