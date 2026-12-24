import Foundation

/// A change to a watched conversation.
public struct TranscriptUpdate: Decodable, Equatable, Sendable {
  public var conversationId: String
  /// A reset replaces every row. Otherwise rows replace the ones with their
  /// ids, and `removed` ids go away.
  public var reset: Bool
  public var rows: [TranscriptRow]
  /// Where a row new to this update goes: after the named row, or first when nil.
  public var after: [String: String?]
  public var removed: [String]
  public var status: AgentStatus
}

public struct AgentStatus: Decodable, Equatable, Sendable {
  public var busy: Bool
  /// What the agent is doing, such as "Thinking" or a tool's label.
  public var activity: String?

  public init(busy: Bool, activity: String? = nil) {
    self.busy = busy
    self.activity = activity
  }
}

public enum TranscriptRow: Decodable, Equatable, Identifiable, Sendable {
  case user(User)
  case assistant(Assistant)
  case tool(Tool)
  case error(Failure)
  case entry(Entry)

  /// Times are milliseconds since 1970.
  public struct User: Decodable, Equatable, Sendable {
    public var id: String
    public var requestId: String
    public var text: String
    /// Waiting for the current run to finish.
    public var queued: Bool
    /// Set while queued, so the prompt can be withdrawn.
    public var submissionId: Int?
    public var time: Double?
  }

  public struct Assistant: Decodable, Equatable, Sendable {
    public var id: String
    public var text: String
    public var reasoning: String?
    public var streaming: Bool
    public var time: Double?
  }

  public struct Tool: Decodable, Equatable, Sendable {
    public enum Status: String, Decodable, Sendable {
      case queued, running, done, failed, stopped
    }

    public var id: String
    public var name: String
    public var label: String
    /// What the call works on, such as a path or a search.
    public var subject: String?
    public var status: Status
    public var output: String?
    /// What a Swift tool returned in `ToolResult.details`.
    public var details: JSONValue?
    public var time: Double?
  }

  public struct Failure: Decodable, Equatable, Sendable {
    public var id: String
    /// What the provider or Pi said.
    public var text: String
    /// The provider whose request failed, or `nil` when something else did.
    public var provider: String?
    /// `missingCredentials` when the provider has to be connected again.
    public var code: AgentError.Code?
  }

  /// An entry the app added itself.
  public struct Entry: Decodable, Equatable, Sendable {
    public var id: String
    public var kind: String
    public var data: JSONValue?

    private enum CodingKeys: String, CodingKey { case id, kind = "entryKind", data }
  }

  public var id: String {
    switch self {
    case .user(let row): row.id
    case .assistant(let row): row.id
    case .tool(let row): row.id
    case .error(let row): row.id
    case .entry(let row): row.id
    }
  }

  private enum CodingKeys: String, CodingKey { case kind }

  private enum Kind: String, Decodable { case user, assistant, tool, error, entry }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    switch try container.decode(Kind.self, forKey: .kind) {
    case .user: self = .user(try User(from: decoder))
    case .assistant: self = .assistant(try Assistant(from: decoder))
    case .tool: self = .tool(try Tool(from: decoder))
    case .error: self = .error(try Failure(from: decoder))
    case .entry: self = .entry(try Entry(from: decoder))
    }
  }
}
