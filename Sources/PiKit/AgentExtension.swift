import Foundation

/// A named group of tools, prompt sections, hooks, wrappers and tasks, written in Swift.
///
/// Install it in a `Registry`. Extensions apply in the order they were
/// installed, and a tool replaces an earlier one of the same name.
public struct AgentExtension {
  /// Names it in logs and in `ConversationSettings`. Each extension of a registry has its own.
  public var name: String
  public var tools: [any AgentTool]
  public var sections: [Section]
  public var hooks: [AgentHook]
  public var wrappers: [AgentWrapper]
  public var tasks: [any AgentTask]
  /// Set for one that PiKit has in JavaScript, which has nothing else.
  private var builtIn: String?

  /// `read`, `write`, `edit`, `ls`, `find`, `grep` and `delete`, which work in
  /// the harness's environment. Its name is `files`.
  public static let fileTools = AgentExtension(builtIn: "files")

  /// `apply_patch`, which changes files with the patches OpenAI's models are
  /// trained to write. Offer it to them in place of `write`, `edit` and
  /// `delete`. Its name is `patch`.
  public static let patchTool = AgentExtension(builtIn: "patch")

  /// `tool_search`, with which the model finds deferred tools. Its name is `tool-search`.
  public static let toolSearch = AgentExtension(builtIn: "tool-search")

  private init(builtIn: String) {
    self.init(builtIn)
    self.builtIn = builtIn
  }

  public init(
    _ name: String, tools: [any AgentTool] = [], sections: [Section] = [], hooks: [AgentHook] = [],
    wrappers: [AgentWrapper] = [], tasks: [any AgentTask] = []
  ) {
    self.name = name
    self.tools = tools
    self.sections = sections
    self.hooks = hooks
    self.wrappers = wrappers
    self.tasks = tasks
  }

  /// A part of the system prompt that is written again before each request.
  /// The model gets an update only when the text changed, so leave out what
  /// always changes, such as the time.
  public struct Section {
    let name: String
    let isTagged: Bool
    let handler: AgentHandler

    /// `name` is lowercase letters, digits, `_` and `-`. The model sees the
    /// text inside a tag of that name, unless `isTagged` is off. Return `nil`
    /// to leave the section out.
    public init(_ name: String, isTagged: Bool = true, text: @escaping @MainActor (AgentContext) async throws -> String?) {
      self.name = name
      self.isTagged = isTagged
      handler = AgentHandler { (_: JSONValue, context: AgentContext) in try await text(context) }
    }
  }
}

/// Code around a tool or prompt section of another extension or of PiKit.
///
/// When several extensions wrap the same one, the last is the outermost.
public struct AgentWrapper {
  enum Kind: String { case tool, section }

  let kind: Kind
  let target: String
  let handler: AgentHandler

  /// Runs instead of the tool `name`, which `base` runs. Return the base's
  /// result, changed or not, or never call it. A result that waits has to be
  /// returned as it is; this code then runs again when the wait ends.
  public static func tool(
    _ name: String,
    _ run: @escaping @MainActor (AgentHook.ToolCall, ToolContext, WrappedTool) async throws -> ToolResult
  ) -> AgentWrapper {
    AgentWrapper(kind: .tool, target: name, handler: AgentHandler { (call: AgentHook.ToolCall, context: ToolContext) in
      try await run(call, context, WrappedTool(pi: context.pi))
    })
  }

  /// Changes the text of the section `name`, which is `nil` when it is left out.
  public static func section(
    _ name: String, _ change: @escaping @MainActor (String?, AgentContext) async throws -> String?
  ) -> AgentWrapper {
    AgentWrapper(kind: .section, target: name, handler: AgentHandler { (section: SectionText, context: AgentContext) in
      try await change(section.text, context)
    })
  }

  private struct SectionText: Decodable { var text: String? }
}

/// The tool a wrapper is around.
@MainActor
public struct WrappedTool {
  let pi: PiLink

  /// Runs it, with other arguments if given. Those are not checked again. It
  /// throws what the tool throws.
  public func run(_ arguments: JSONValue? = nil) async throws -> ToolResult {
    try await pi.ask("runBase", arguments.map { ["arguments": $0] } ?? [:])
  }
}

/// Code that runs at one point of the agent's work, to watch or change it.
///
/// The hooks are Pi's, under Pi's names. The agent waits for each one except
/// `onRunEnd`, and stopping the agent cancels the hook's task. A hook that
/// throws is logged and skipped, but a `beforeTool` that throws blocks the call.
public struct AgentHook {
  enum Kind: String {
    case beforeTool, afterTool, beforeRequest, beforeProviderRequest, afterResponse, onYield, afterTools, afterRun,
         onRunEnd, beforeCompact
  }

  let kind: Kind
  let handler: AgentHandler

  // MARK: Tools

  /// Before a tool runs. It can take as long as it needs, such as for the
  /// person's approval, and is asked again if the app quits meanwhile. Return
  /// `.wait` to wait without staying in memory.
  public static func beforeTool(
    _ decide: @escaping @MainActor (ToolCall, HookContext) async throws -> ToolDecision
  ) -> AgentHook {
    AgentHook(kind: .beforeTool, handler: AgentHandler(decide))
  }

  /// After a tool ran or failed, before the model reads the result. Return a
  /// result to replace it, or `nil` to keep it. Without `details`, the
  /// replacement keeps the details it had.
  public static func afterTool(
    _ change: @escaping @MainActor (ToolCall, ToolResult, HookContext) async throws -> ToolResult?
  ) -> AgentHook {
    AgentHook(kind: .afterTool, handler: AgentHandler { (event: FinishedCall, context: HookContext) in
      try await change(event.call, event.result, context)
    })
  }

  /// After every tool of one response ended. Pi runs the tasks it returns
  /// before the model goes on. One whose output is `RoundDecision.endRun` ends
  /// the run.
  public static func afterTools(
    _ follow: @escaping @MainActor (ToolRound, HookContext) async throws -> [TaskRequest]
  ) -> AgentHook {
    AgentHook(kind: .afterTools, handler: AgentHandler(follow))
  }

  // MARK: Model requests

  /// Before each request. Return messages to send those instead, this once, or
  /// `nil` to change nothing. The saved conversation stays as it is.
  public static func beforeRequest(
    _ change: @escaping @MainActor (Request, HookContext) async throws -> [JSONValue]?
  ) -> AgentHook {
    AgentHook(kind: .beforeRequest, handler: AgentHandler(change))
  }

  /// Before the finished request goes to the provider. Return a body to send
  /// that instead, or `nil` to change nothing. Its format is the provider's
  /// own, so check `api` first. A returned body has its keys in alphabetical
  /// order.
  public static func beforeProviderRequest(
    _ change: @escaping @MainActor (ProviderRequest, HookContext) async throws -> JSONValue?
  ) -> AgentHook {
    AgentHook(kind: .beforeProviderRequest, handler: AgentHandler(change))
  }

  /// After each response of the model, including failed ones.
  public static func afterResponse(
    _ observe: @escaping @MainActor (Response, HookContext) async throws -> Void
  ) -> AgentHook {
    AgentHook(kind: .afterResponse, handler: AgentHandler { (response: Response, context: HookContext) -> JSONValue in
      try await observe(response, context)
      return .null
    })
  }

  // MARK: Runs

  /// When the model gives its final answer. The first hook that returns
  /// something other than `accept` decides. Nothing else limits how often the
  /// agent is sent back, so stop at some point.
  public static func onYield(
    _ review: @escaping @MainActor (Response, HookContext) async throws -> AnswerReview
  ) -> AgentHook {
    AgentHook(kind: .onYield, handler: AgentHandler(review))
  }

  /// After a run answered. Pi runs the tasks it returns, and the conversation
  /// stays busy until they end. Not called for a run that failed or was stopped.
  public static func afterRun(
    _ follow: @escaping @MainActor (Run, HookContext) async throws -> [TaskRequest]
  ) -> AgentHook {
    AgentHook(kind: .afterRun, handler: AgentHandler(follow))
  }

  /// When a run ended, however it ended. The agent does not wait for it, and
  /// it is not called later when the app quits first.
  public static func onRunEnd(
    _ observe: @escaping @MainActor (RunEnd, AgentContext) async throws -> Void
  ) -> AgentHook {
    AgentHook(kind: .onRunEnd, handler: AgentHandler { (end: RunEnd, context: AgentContext) -> JSONValue in
      try await observe(end, context)
      return .null
    })
  }

  /// Before older messages are replaced with a summary to save space. The
  /// first hook that decides something other than `summarize` wins.
  public static func beforeCompact(
    _ decide: @escaping @MainActor (Compaction, HookContext) async throws -> CompactionDecision
  ) -> AgentHook {
    AgentHook(kind: .beforeCompact, handler: AgentHandler(decide))
  }
}

// MARK: - What hooks receive and return

public extension AgentHook {
  struct ToolCall: Decodable, Sendable {
    public let id: String
    public let name: String
    public let arguments: JSONValue
    /// The call that made this one, when a tool did.
    public let parentID: String?
  }

  enum ToolDecision: Encodable, Equatable, Sendable {
    case run
    /// Runs the tool with other arguments, which are checked like the model's.
    case runWith(JSONValue)
    /// Does not run the tool. The model reads the reason.
    case block(String)
    /// Asks every `beforeTool` again after a time or signal. It cannot wait for tasks.
    case wait(AgentWait)

    private enum CodingKeys: String, CodingKey { case arguments, block, sleep }

    public func encode(to encoder: Encoder) throws {
      var container = encoder.container(keyedBy: CodingKeys.self)
      switch self {
      case .run: break
      case .runWith(let arguments): try container.encode(arguments, forKey: .arguments)
      case .block(let reason): try container.encode(reason, forKey: .block)
      case .wait(let wait):
        guard wait.kind == .sleep else {
          throw AgentError(.failed, "A hook cannot wait for tasks")
        }
        try container.encode(wait, forKey: .sleep)
      }
    }
  }

  /// The entries of one response with tool calls, for `HookContext.entries`.
  struct ToolRound: Decodable, Sendable {
    public let callsEntry: Int
    /// In the order of the calls.
    public let resultEntries: [Int]
  }

  struct Request: Decodable, Sendable {
    /// The messages, in pi-ai's format.
    public let messages: [JSONValue]
  }

  struct ProviderRequest: Decodable, Sendable {
    public let provider: String
    public let modelID: String
    /// The provider API's format, such as `openai-responses` or `anthropic-messages`.
    public let api: String
    public let body: JSONValue
  }

  struct Response: Decodable, Sendable {
    public let text: String
    /// The whole message in pi-ai's format, with its usage and stop reason.
    public let message: JSONValue
  }

  enum AnswerReview: Encodable, Equatable, Sendable {
    case accept
    /// Sends the agent back to work with this message.
    case sendBack(String)
    /// Lets tasks decide, each with an `AnswerDecision` as its output. The
    /// first in this order that sends the agent back wins.
    case decide([TaskRequest])

    private enum CodingKeys: String, CodingKey { case text = "continue", tasks }

    public func encode(to encoder: Encoder) throws {
      var container = encoder.container(keyedBy: CodingKeys.self)
      switch self {
      case .accept: break
      case .sendBack(let text): try container.encode(text, forKey: .text)
      case .decide(let tasks): try container.encode(tasks, forKey: .tasks)
      }
    }
  }

  /// A run that answered, with the ids of its entries.
  struct Run: Decodable, Sendable {
    /// `answer`, or `terminate` when a tool ended the run.
    public let reason: String
    public let firstEntry: Int
    public let answerEntry: Int
    public let lastEntry: Int
  }

  struct RunEnd: Decodable, Sendable {
    public enum Outcome: String, Decodable, Sendable { case answered, stopped, failed }

    public let outcome: Outcome
    /// The answer, when the run ended with one.
    public let answer: String?
    /// Pi's reason, such as `answer`, `aborted`, `model_error` or `turn_limit`.
    public let reason: String
    /// What went wrong, when Pi says.
    public let detail: String?
    public let firstEntry: Int?
    public let lastEntry: Int?
  }

  struct Compaction: Decodable, Sendable {
    /// `manual`, `threshold` or `overflow`.
    public let reason: String
    /// The messages the summary replaces, in pi-ai's format.
    public let messages: [JSONValue]
    /// What the app asked for with `compact`.
    public let instructions: String?
  }

  enum CompactionDecision: Encodable, Equatable, Sendable {
    /// Lets the model write the summary.
    case summarize
    /// Uses this summary instead.
    case use(String)
    /// Keeps the messages as they are.
    case decline

    private enum CodingKeys: String, CodingKey { case kind, summary }

    public func encode(to encoder: Encoder) throws {
      var container = encoder.container(keyedBy: CodingKeys.self)
      switch self {
      case .summarize: break
      case .use(let summary):
        try container.encode("summary", forKey: .kind)
        try container.encode(summary, forKey: .summary)
      case .decline: try container.encode("decline", forKey: .kind)
      }
    }
  }

  /// A call with its result, in one JSON object.
  private struct FinishedCall: Decodable {
    let call: ToolCall
    let result: ToolResult

    private enum CodingKeys: String, CodingKey { case result }

    init(from decoder: Decoder) throws {
      call = try ToolCall(from: decoder)
      result = try decoder.container(keyedBy: CodingKeys.self).decode(ToolResult.self, forKey: .result)
    }
  }
}

// MARK: - The bridge

extension AgentExtension {
  /// Describes the extension to JavaScript, which calls its functions by the ids `add` gives them.
  @MainActor
  func definition(_ add: (AgentHandler) -> String) throws -> JSONValue {
    if let builtIn {
      return ["builtIn": .string(builtIn)]
    }
    return [
      "name": .string(name),
      "tools": .array(try tools.map { try $0.definition(add) }),
      "sections": .array(sections.map {
        ["name": .string($0.name), "isTagged": .bool($0.isTagged), "handler": .string(add($0.handler))]
      }),
      "hooks": .array(hooks.map { ["kind": .string($0.kind.rawValue), "handler": .string(add($0.handler))] }),
      "wraps": .array(wrappers.map {
        ["kind": .string($0.kind.rawValue), "target": .string($0.target), "handler": .string(add($0.handler))]
      }),
      "tasks": .array(tasks.map { $0.definition(add) }),
    ]
  }
}
