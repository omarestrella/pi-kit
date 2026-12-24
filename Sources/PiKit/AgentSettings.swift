import Foundation

/// How every conversation of an agent runs. What is `nil` is Pi's default.
public struct AgentSettings: Encodable, Equatable, Sendable {
  /// Tries of a failed model request.
  public struct Retry: Encodable, Equatable, Sendable {
    public var isEnabled: Bool?
    public var maxRetries: Int?
    /// The first pause, which doubles each time up to `maxDelay`.
    public var baseDelay: Duration?
    public var maxDelay: Duration?

    public init(isEnabled: Bool? = nil, maxRetries: Int? = nil, baseDelay: Duration? = nil, maxDelay: Duration? = nil) {
      self.isEnabled = isEnabled
      self.maxRetries = maxRetries
      self.baseDelay = baseDelay
      self.maxDelay = maxDelay
    }

    private enum CodingKeys: String, CodingKey {
      case isEnabled = "enabled", maxRetries, baseDelay = "baseDelayMs", maxDelay = "maxAgentDelayMs"
    }

    public func encode(to encoder: Encoder) throws {
      var container = encoder.container(keyedBy: CodingKeys.self)
      try container.encodeIfPresent(isEnabled, forKey: .isEnabled)
      try container.encodeIfPresent(maxRetries, forKey: .maxRetries)
      try container.encodeIfPresent(baseDelay?.milliseconds, forKey: .baseDelay)
      try container.encodeIfPresent(maxDelay?.milliseconds, forKey: .maxDelay)
    }
  }

  /// Requests to the model's provider.
  public struct Requests: Encodable, Equatable, Sendable {
    public enum CacheRetention: String, Encodable, Sendable { case none, short, long }

    public var timeout: Duration?
    public var headers: [String: String]?
    /// How long the provider keeps the prompt cached.
    public var cacheRetention: CacheRetention?

    public init(timeout: Duration? = nil, headers: [String: String]? = nil, cacheRetention: CacheRetention? = nil) {
      self.timeout = timeout
      self.headers = headers
      self.cacheRetention = cacheRetention
    }

    private enum CodingKeys: String, CodingKey { case timeout = "timeoutMs", headers, cacheRetention }

    public func encode(to encoder: Encoder) throws {
      var container = encoder.container(keyedBy: CodingKeys.self)
      try container.encodeIfPresent(timeout?.milliseconds, forKey: .timeout)
      try container.encodeIfPresent(headers, forKey: .headers)
      try container.encodeIfPresent(cacheRetention, forKey: .cacheRetention)
    }
  }

  public enum ToolExecution: String, Encodable, Sendable { case parallel, sequential }

  /// How many waiting prompts the agent takes at once.
  public enum QueueMode: String, Encodable, Sendable {
    case all
    case oneAtATime = "one-at-a-time"
  }

  /// What happens to the prompts waiting behind a run that failed.
  public enum FailedRun: String, Encodable, Sendable {
    /// They wait for the next prompt.
    case keep
    case `continue`
    /// They end without an answer.
    case withdraw
  }

  public var retry: Retry?
  public var compaction: CompactionSettings?
  public var requests: Requests?
  public var toolExecution: ToolExecution?
  public var steeringMode: QueueMode?
  public var followUpMode: QueueMode?
  public var afterFailedRun: FailedRun?
  /// How often in a row the app may quit during the same step before Pi gives up on it.
  public var restartLimit: Int?

  public init(
    retry: Retry? = nil, compaction: CompactionSettings? = nil, requests: Requests? = nil,
    toolExecution: ToolExecution? = nil, steeringMode: QueueMode? = nil, followUpMode: QueueMode? = nil,
    afterFailedRun: FailedRun? = nil, restartLimit: Int? = nil
  ) {
    self.retry = retry
    self.compaction = compaction
    self.requests = requests
    self.toolExecution = toolExecution
    self.steeringMode = steeringMode
    self.followUpMode = followUpMode
    self.afterFailedRun = afterFailedRun
    self.restartLimit = restartLimit
  }

  private enum CodingKeys: String, CodingKey {
    case retry, compaction, requests = "stream", toolExecution, steeringMode, followUpMode, afterFailedRun, restartLimit
  }
}

/// When older messages become a summary, in tokens. What is `nil` stays as it is.
public struct CompactionSettings: Encodable, Equatable, Sendable {
  public var isEnabled: Bool?
  /// Room kept free for the answer.
  public var reserveTokens: Int?
  /// How much of the recent conversation a summary leaves as it is.
  public var keepRecentTokens: Int?
  /// How long before the limit a summary starts in the background. 0 turns that off.
  public var backgroundTokens: Int?

  public init(
    isEnabled: Bool? = nil, reserveTokens: Int? = nil, keepRecentTokens: Int? = nil, backgroundTokens: Int? = nil
  ) {
    self.isEnabled = isEnabled
    self.reserveTokens = reserveTokens
    self.keepRecentTokens = keepRecentTokens
    self.backgroundTokens = backgroundTokens
  }

  private enum CodingKeys: String, CodingKey {
    case isEnabled = "enabled", reserveTokens, keepRecentTokens, backgroundTokens
  }
}

/// How one conversation differs from the rest. What is `nil` stays as it is.
public struct ConversationSettings: Encodable, Equatable, Sendable {
  public enum Selection: Encodable, Equatable, Sendable {
    case all
    /// These, in this order.
    case only([String])
    case except([String])

    private enum CodingKeys: String, CodingKey { case only, except }

    public func encode(to encoder: Encoder) throws {
      switch self {
      case .all:
        var container = encoder.singleValueContainer()
        try container.encodeNil()
      case .only(let names):
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(names, forKey: .only)
      case .except(let names):
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(names, forKey: .except)
      }
    }
  }

  /// A prompt brings its own model and reasoning, so these are for
  /// conversations a tool or task starts.
  public var model: AgentState.Model?
  /// One of the model's reasoning levels.
  public var reasoning: String?
  /// By name. PiKit's own tools and the configuration's are always there.
  public var extensions: Selection?
  /// The tools that can run, by name.
  public var tools: Selection?
  /// The tools the model is offered, of those that can run.
  public var offeredTools: Selection?
  /// Added to the system prompt. Empty removes them.
  public var instructions: String?
  /// How many rounds of tool calls a run may take. 0 removes the limit.
  public var maxTurns: Int?
  public var compaction: CompactionSettings?

  public init(
    model: AgentState.Model? = nil, reasoning: String? = nil, extensions: Selection? = nil, tools: Selection? = nil,
    offeredTools: Selection? = nil, instructions: String? = nil, maxTurns: Int? = nil,
    compaction: CompactionSettings? = nil
  ) {
    self.model = model
    self.reasoning = reasoning
    self.extensions = extensions
    self.tools = tools
    self.offeredTools = offeredTools
    self.instructions = instructions
    self.maxTurns = maxTurns
    self.compaction = compaction
  }
}

/// The tokens and money the agent used.
public struct AgentUsage: Decodable, Equatable, Sendable {
  public struct Tokens: Decodable, Equatable, Sendable {
    public struct Cost: Decodable, Equatable, Sendable {
      /// US dollars, from the providers' list prices.
      public let total: Double
    }

    public let input: Int
    public let output: Int
    public let cacheRead: Int
    public let cacheWrite: Int
    public let totalTokens: Int
    public let cost: Cost
  }

  /// By `provider/model`.
  public let models: [String: Tokens]
  /// By tool name, for tools that report any.
  public let tools: [String: Tokens]
}

/// A task that has not ended, one of the app's or one of Pi's.
public struct LiveTask: Decodable, Equatable, Identifiable, Sendable {
  public enum Status: String, Decodable, Sendable {
    case running, pending, waiting, sleeping, completing
    /// No installed extension has this task.
    case blocked
  }

  public let id: Int
  /// The `AgentTask` name, or one of Pi's such as `pi.tool`.
  public let name: String
  public let conversationID: String?
  /// The task that started it.
  public let ownerID: Int?
  public let status: Status
  public let input: JSONValue
  public let isBackground: Bool
}

private extension Duration {
  var milliseconds: Int {
    Int(components.seconds) * 1000 + Int(components.attoseconds / 1_000_000_000_000_000)
  }
}
