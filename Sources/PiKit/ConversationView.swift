import Foundation

/// A conversation as it is saved, and what it does now.
public struct ConversationView: Equatable, Sendable {
  /// The newest entries when the watch began, and all that came since, oldest first.
  public internal(set) var entries: [AgentEntry] = []
  /// The entry before the first of `entries`, which `Conversation.entries(to:)` reads from.
  public internal(set) var before: Int?
  public internal(set) var live = LiveState()
  /// What waits for the current work, oldest first.
  public internal(set) var inbox: [InboxItem] = []

  public init() {}
}

/// One entry of a conversation's history. An entry never changes.
public struct AgentEntry: Decodable, Equatable, Identifiable, Sendable {
  public let id: Int
  /// Such as `pi.assistant`, or the kind the app gave its own entry.
  public let kind: String
  public let data: JSONValue?
  /// What the model reads of it. The data of images is left out.
  public let messages: [AgentMessage]
  /// The task that wrote it.
  public let taskID: Int?

  /// What a tool's result says to a person, or `nil` for other entries. Pi
  /// ends the message with errors in tags for the model, which this leaves out.
  public var toolOutput: String? {
    guard let message = messages.first, message.role == .toolResult else { return nil }
    guard let diagnostics = data?.objectValue?["diagnostics"]?.arrayValue, !diagnostics.isEmpty else {
      return message.text
    }
    let output = message.content.dropLast().compactMap { if case .text(let text) = $0 { text } else { nil } }
    let errors = diagnostics.compactMap(\.objectValue).filter { $0["severity"] == "error" }
    return (output + errors.compactMap { $0["message"]?.stringValue }).filter { !$0.isEmpty }.joined(separator: "\n")
  }
}

/// One of pi-ai's messages.
public struct AgentMessage: Decodable, Equatable, Sendable {
  public enum Role: String, Decodable, Sendable { case system, user, assistant, toolResult }

  public struct ToolCall: Decodable, Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let arguments: JSONValue
  }

  public enum Content: Equatable, Sendable {
    case text(String)
    /// Reasoning. A provider can keep it to itself, and the text is empty then.
    case thinking(String)
    case toolCall(ToolCall)
    /// Its data is left out.
    case image(mimeType: String)
  }

  public let role: Role
  public let content: [Content]
  public let time: Date?

  // An answer has these.
  public let provider: String?
  public let model: String?
  /// `stop`, `length`, `toolUse`, `error` or `aborted`.
  public let stopReason: String?
  public let errorMessage: String?

  // A tool's result has these.
  public let toolCallID: String?
  public let toolName: String?
  public let isError: Bool
  /// Of the tool, for the app. The model does not read it.
  public let details: JSONValue?

  /// The text parts, a blank line apart.
  public var text: String {
    content.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined(separator: "\n\n")
  }

  private enum CodingKeys: String, CodingKey {
    case role, content, time = "timestamp", provider, model, stopReason, errorMessage, toolCallID = "toolCallId",
         toolName, isError, details
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    role = try container.decode(Role.self, forKey: .role)
    // A message can have plain text as its content.
    content = if let text = try? container.decode(String.self, forKey: .content) {
      [.text(text)]
    } else {
      try container.decodeIfPresent([Content].self, forKey: .content) ?? []
    }
    time = try container.decodeIfPresent(Double.self, forKey: .time).map { Date(timeIntervalSince1970: $0 / 1000) }
    provider = try container.decodeIfPresent(String.self, forKey: .provider)
    model = try container.decodeIfPresent(String.self, forKey: .model)
    stopReason = try container.decodeIfPresent(String.self, forKey: .stopReason)
    errorMessage = try container.decodeIfPresent(String.self, forKey: .errorMessage)
    toolCallID = try container.decodeIfPresent(String.self, forKey: .toolCallID)
    toolName = try container.decodeIfPresent(String.self, forKey: .toolName)
    isError = try container.decodeIfPresent(Bool.self, forKey: .isError) ?? false
    details = try container.decodeIfPresent(JSONValue.self, forKey: .details)
  }
}

extension AgentMessage.Content: Decodable {
  private enum CodingKeys: String, CodingKey { case type, text, thinking, redacted, mimeType }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    switch try container.decode(String.self, forKey: .type) {
    case "thinking":
      // Redacted reasoning is an opaque payload for the provider.
      let isRedacted = try container.decodeIfPresent(Bool.self, forKey: .redacted) ?? false
      self = .thinking(isRedacted ? "" : try container.decodeIfPresent(String.self, forKey: .thinking) ?? "")
    case "toolCall":
      self = .toolCall(try AgentMessage.ToolCall(from: decoder))
    case "image":
      self = .image(mimeType: try container.decode(String.self, forKey: .mimeType))
    default:
      self = .text(try container.decodeIfPresent(String.self, forKey: .text) ?? "")
    }
  }
}

/// What a conversation does now. Everything is `nil` or empty while it is idle,
/// except how the last run failed.
public struct LiveState: Decodable, Equatable, Sendable {
  public struct Run: Decodable, Equatable, Sendable {
    public let taskID: Int
    /// The submissions it answers.
    public let inputs: [Int]
    /// How many rounds of tool calls it took so far.
    public let turns: Int

    private enum CodingKeys: String, CodingKey { case taskID = "taskId", inputs, turns }
  }

  /// A request to the model.
  public struct Generation: Decodable, Equatable, Sendable {
    public struct Retry: Decodable, Equatable, Sendable { public let error: String }
    public struct Deferred: Decodable, Equatable, Sendable {}

    public let attempt: Int
    /// The answer so far.
    public let message: AgentMessage?
    /// Set while it waits to ask again.
    public let retry: Retry?
    /// Set while the provider works on the answer without a connection.
    public let deferred: Deferred?
  }

  public struct Tool: Decodable, Equatable, Identifiable, Sendable {
    public enum Status: String, Decodable, Sendable { case pending, running, sleeping, waiting, done }

    /// The id of the model's call.
    public let id: String
    public let name: String
    public let status: Status
    public let output: String?
    public let details: JSONValue?
    public let taskID: Int?

    private enum CodingKeys: String, CodingKey { case id = "callId", name, status, output, details, taskID = "taskId" }
  }

  public struct RunFailure: Decodable, Equatable, Sendable {
    /// Such as `model_error`, `aborted`, `interrupted`, `restart_limit` or `turn_limit`.
    public let reason: String
    public let detail: String?
  }

  public struct Compaction: Decodable, Equatable, Sendable {
    /// `manual`, `threshold` or `overflow`.
    public let trigger: String
    /// Whether the run waits for it.
    public let blocking: Bool
  }

  public let run: Run?
  public let generation: Generation?
  public let tools: [Tool]
  public let compactions: [Compaction]
  /// How the last run failed, until the next one starts.
  public let runFailure: RunFailure?

  init() {
    run = nil
    generation = nil
    tools = []
    compactions = []
    runFailure = nil
  }

  private enum CodingKeys: String, CodingKey { case run, generation, tools, compactions, runFailure }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    run = try container.decodeIfPresent(Run.self, forKey: .run)
    generation = try container.decodeIfPresent(Generation.self, forKey: .generation)
    tools = try container.decodeIfPresent([Tool].self, forKey: .tools) ?? []
    compactions = try container.decodeIfPresent([Compaction].self, forKey: .compactions) ?? []
    runFailure = try container.decodeIfPresent(RunFailure.self, forKey: .runFailure)
  }
}

/// A submission that waits in a conversation.
public struct InboxItem: Decodable, Equatable, Identifiable, Sendable {
  public enum Mode: String, Decodable, Sendable { case steer, followUp, write }

  public struct Entry: Decodable, Equatable, Sendable {
    public let kind: String
    public let data: JSONValue?
  }

  /// The submission's id, which withdraws it.
  public let id: Int
  public let mode: Mode
  /// What it will be in the history, if not `pi.user`.
  public let entry: Entry?
}

/// A change to a watched conversation has the same parts, with only the entries that are new.
extension ConversationView: Decodable {
  private enum CodingKeys: String, CodingKey { case entries, before, live, inbox }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    entries = try container.decode([AgentEntry].self, forKey: .entries)
    before = try container.decodeIfPresent(Int.self, forKey: .before)
    live = try container.decode(LiveState.self, forKey: .live)
    inbox = try container.decode([InboxItem].self, forKey: .inbox)
  }
}
