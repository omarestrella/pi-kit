import Foundation

/// Where the agent keeps provider credentials, each as pi-ai credential JSON:
/// `{"type":"api_key","key":"…"}` for an API key, or
/// `{"type":"oauth","access":"…","refresh":"…","expires":…}` for a sign-in,
/// which expires at a time in milliseconds since 1970 and can have fields of
/// the app's own. Back it with the Keychain.
@MainActor
public protocol AgentCredentials: AnyObject {
  /// `provider` is the `id` of a `ModelProvider`.
  func credential(for provider: String) -> String?
  /// Saves a credential the agent changed, or deletes it when `nil`.
  func saveCredential(_ credential: String?, for provider: String)
  /// Refreshes a sign-in that is about to expire, saves it, and returns it.
  /// Every open agent asks here, so a refresh token is used once.
  func refreshCredential(for provider: String) async throws -> String
}

public extension AgentCredentials {
  /// For apps whose providers all take an API key.
  func refreshCredential(for provider: String) async throws -> String {
    throw AgentError(.failed, "\(provider) has no sign-in to refresh")
  }
}

/// One chat model the agent can use, from a provider that is ready.
public struct AgentModel: Decodable, Hashable, Sendable {
  public let provider: String
  public let id: String
  public let name: String
  /// The reasoning levels the model accepts, from `none` up to `max`.
  public let reasoning: [String]
  public let images: Bool
  public let contextWindow: Int
}

public struct AgentError: LocalizedError, Equatable {
  public enum Code: String, Decodable, Sendable {
    case invalidCommand = "invalid_command"
    /// Another conversation is working, or this one is with another model.
    case busy = "session_busy"
    case missingCredentials = "missing_credentials"
    case unknownModel = "unknown_model"
    case failed
  }

  public let code: Code
  public let message: String

  public init(_ code: Code = .failed, _ message: String) {
    self.code = code
    self.message = message
  }

  public var errorDescription: String? { message }
}

/// Something the person asked for.
public struct AgentPrompt: Sendable {
  public enum WhenBusy: String, Sendable {
    /// Runs after the current work.
    case followUp
    /// Joins the current work at its next step.
    case steer
  }

  public var conversationID: String
  /// The app's id for this prompt. Sending it again never runs it twice.
  public var requestID: String
  /// What the transcript shows.
  public var text: String
  /// What the model reads: the text, and anything the app adds to it.
  public var content: [AgentContent]
  public var provider: String
  public var modelID: String
  /// One of the model's reasoning levels.
  public var reasoning: String
  public var whenBusy: WhenBusy

  public init(
    conversationID: String, requestID: String, text: String, content: [AgentContent]? = nil,
    provider: String, modelID: String, reasoning: String, whenBusy: WhenBusy = .followUp
  ) {
    self.conversationID = conversationID
    self.requestID = requestID
    self.text = text
    self.content = content ?? [.text(text)]
    self.provider = provider
    self.modelID = modelID
    self.reasoning = reasoning
    self.whenBusy = whenBusy
  }
}

/// Pi, the coding agent, working in one folder. It runs in its own
/// JavaScriptCore context on the main actor, keeps its conversations in SQLite,
/// and edits the folder in place.
@MainActor
public final class PiAgent {
  public struct Configuration {
    /// Files the agent can read beside the folder's own, such as skills. They
    /// are not written to disk.
    public struct ReadOnlyFolder {
      /// Where the agent finds them, relative to the folder.
      public var path: String
      /// Contents by path inside it.
      public var files: [String: String]

      public init(path: String, files: [String: String]) {
        self.path = path
        self.files = files
      }
    }

    /// The folder the agent works in, which it sees as `/workspace`.
    public var folder: URL
    /// Where the agent keeps its database.
    public var storage: URL
    /// The system prompt.
    public var instructions: String
    /// Where models come from, in the order `PiAgent.models` lists them.
    public var providers: [ModelProvider]
    public var tools: [any AgentTool]
    public var extensions: [AgentExtension]
    public var settings: AgentSettings
    /// Whether the agent gets `read`, `write`, `edit`, `ls`, `find`, `grep`
    /// and `delete`, which work inside its folder.
    public var hasFileTools: Bool
    public var readOnlyFolder: ReadOnlyFolder?
    /// Names of files and folders the agent never sees, such as `.git`.
    public var hiddenNames: Set<String>
    /// Whether opening the agent picks up unfinished work. Without it, nothing
    /// runs until ``PiAgent/resume()`` and conversations can still be read. A
    /// prompt, a signal, a new task, a stop or `waitForIdle` resumes it too.
    public var resumesWork: Bool

    public init(
      folder: URL, storage: URL, instructions: String, providers: [ModelProvider] = ModelProvider.builtIn,
      tools: [any AgentTool] = [], extensions: [AgentExtension] = [], settings: AgentSettings = AgentSettings(),
      hasFileTools: Bool = true,
      readOnlyFolder: ReadOnlyFolder? = nil, hiddenNames: Set<String> = [],
      resumesWork: Bool = true
    ) {
      self.folder = folder
      self.storage = storage
      self.instructions = instructions
      self.providers = providers
      self.tools = tools
      self.extensions = extensions
      self.settings = settings
      self.hasFileTools = hasFileTools
      self.readOnlyFolder = readOnlyFolder
      self.hiddenNames = hiddenNames
      self.resumesWork = resumesWork
    }
  }

  public struct Events {
    /// A change to a watched conversation.
    public var transcript: (TranscriptUpdate) -> Void
    /// The relative paths an agent edit changed.
    public var filesChanged: ([String]) -> Void
    public var log: (String) -> Void

    public init(
      transcript: @escaping (TranscriptUpdate) -> Void = { _ in },
      filesChanged: @escaping ([String]) -> Void = { _ in },
      log: @escaping (String) -> Void = { _ in }
    ) {
      self.transcript = transcript
      self.filesChanged = filesChanged
      self.log = log
    }
  }

  /// One turn of a scripted model, which stands in for a provider in tests.
  public struct ScriptedTurn: Encodable, Sendable {
    struct ToolCall: Encodable {
      var name: String
      var arguments: JSONValue
    }

    var text: String?
    var toolCalls: [ToolCall] = []

    public static func text(_ text: String) -> ScriptedTurn { ScriptedTurn(text: text) }

    public static func tool(_ name: String, _ arguments: JSONValue = [:]) -> ScriptedTurn {
      tools([(name, arguments)])
    }

    /// Several calls in one response, which run at the same time.
    public static func tools(_ calls: [(name: String, arguments: JSONValue)]) -> ScriptedTurn {
      ScriptedTurn(toolCalls: calls.map { ToolCall(name: $0.name, arguments: $0.arguments) })
    }
  }

  let runtime: AgentRuntime

  /// Opens the agent's database and resumes interrupted work, unless
  /// ``Configuration/resumesWork`` is off. `scripted` replaces every provider with the model `scripted/model`, for tests.
  public init(
    _ configuration: Configuration, credentials: AgentCredentials, events: Events,
    scripted: [ScriptedTurn]? = nil
  ) async throws {
    runtime = try AgentRuntime(
      folder: configuration.folder, storage: configuration.storage, providers: configuration.providers,
      credentials: credentials, events: events
    )

    var options: [String: Any] = [
      "instructions": configuration.instructions,
      "providers": try Self.json(configuration.providers),
      "hasFileTools": configuration.hasFileTools,
      "tools": try configuration.tools.map { try $0.definition(runtime.functions) },
      "extensions": try configuration.extensions.map { try $0.definition(runtime.functions) },
      "settings": try Self.json(configuration.settings),
      "hiddenNames": configuration.hiddenNames.sorted(),
      "resumesWork": configuration.resumesWork,
    ]
    options["readOnlyFolder"] = configuration.readOnlyFolder.map { ["path": $0.path, "files": $0.files] }
    options["scripted"] = try scripted.map { try Self.json($0) }

    do {
      try await runtime.invoke("open", options)
    } catch {
      runtime.close()
      throw error
    }
  }

  /// Sends a prompt. Returns its submission id, which withdraws it while it is queued.
  public func submit(_ prompt: AgentPrompt) async throws -> Int {
    let value = try await send("submit", [
      "input": [
        "conversationId": prompt.conversationID, "requestId": prompt.requestID, "text": prompt.text,
        "content": try Self.json(prompt.content),
        "model": ["provider": prompt.provider, "modelId": prompt.modelID],
        "reasoning": prompt.reasoning, "whenBusy": prompt.whenBusy.rawValue,
      ] as [String: Any],
    ]) as? [String: Any]

    guard let id = value?["submissionId"] as? Int else {
      throw AgentError(.failed, "The agent did not accept the prompt")
    }

    return id
  }

  /// Sends the whole conversation now as a reset, then every change.
  public func watch(conversationID: String) async throws {
    try await send("watch", ["conversationId": conversationID])
  }

  public func unwatch(conversationID: String) async throws {
    try await send("unwatch", ["conversationId": conversationID])
  }

  /// Stops the current run, or withdraws one queued prompt.
  public func stop(conversationID: String, submissionID: Int? = nil) async throws {
    var command: [String: Any] = ["conversationId": conversationID]
    command["submissionId"] = submissionID
    try await send("abort", command)
  }

  /// Stops one task and leaves the rest of the run going.
  public func cancelTask(_ taskID: Int, conversationID: String) async throws {
    try await send("cancelTask", ["conversationId": conversationID, "taskId": taskID])
  }

  /// An archived conversation takes no more prompts.
  public func archive(conversationID: String) async throws {
    try await send("archive", ["conversationId": conversationID, "archived": true])
  }

  /// The ids of every conversation, archived ones included, but not those a tool or task started.
  public func conversationIDs() async throws -> Set<String> {
    Set(try await send("conversations") as? [String] ?? [])
  }

  /// Picks up unfinished work, for an agent opened without doing so.
  public func resume() async throws {
    try await send("resume")
  }

  /// Waits until no prompt or task is running. This resumes unfinished work.
  public func waitForIdle() async throws {
    try await send("waitForIdle")
  }

  /// Stops running tools and closes the database. Unfinished work resumes the
  /// next time an agent opens it.
  public func close() async {
    _ = try? await send("close")
    runtime.close()
  }

  /// The chat models of every provider that is ready to use: one with a saved
  /// credential, or that needs none.
  public static func models(
    providers: [ModelProvider] = ModelProvider.builtIn, credentials: AgentCredentials
  ) async throws -> [AgentModel] {
    let scratch = FileManager.default.temporaryDirectory
      .appendingPathComponent("pi-kit-models-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: scratch) }

    let runtime = try AgentRuntime(
      folder: scratch, storage: scratch, providers: providers, credentials: credentials, events: Events()
    )
    defer { runtime.close() }

    let value = try await runtime.invoke("models", ["providers": try json(providers)]) ?? []
    let data = try JSONSerialization.data(withJSONObject: value)

    return try JSONDecoder().decode([AgentModel].self, from: data)
  }

  @discardableResult
  func send(_ type: String, _ command: [String: Any] = [:]) async throws -> Any? {
    try await runtime.invoke("handle", command.merging(["type": type]) { _, type in type })
  }

  static func json(_ value: some Encodable) throws -> Any {
    try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
  }
}
