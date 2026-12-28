import Foundation

/// Something the agent can do, written in Swift.
///
/// The model reads `name`, `description` and `parameters`. PiKit checks each
/// call's arguments against `parameters` before it decodes them.
public protocol AgentTool {
  associatedtype Arguments: Decodable

  var name: String { get }
  /// What the transcript calls it, such as "Take a photo".
  var label: String { get }
  var description: String { get }
  var parameters: JSONSchema { get }
  /// Whether to run the tool again when the app quit during a call. Without
  /// that, the model is told the call was interrupted.
  var rerunsAfterRestart: Bool { get }
  /// Whether the model's other calls wait for this one.
  var runsAlone: Bool { get }
  /// Who can call it: the model, other tools, or both.
  var callers: Set<ToolCaller> { get }
  /// Whether the model only learns of the tool when it searches for one that
  /// fits, which keeps many tools from filling every request.
  var isDeferred: Bool { get }
  var outputLimits: ToolOutputLimits? { get }
  /// The schema of `ToolResult.structured`, for tools that call this one.
  var resultSchema: JSONSchema? { get }

  /// Runs one call. The task is cancelled when the person stops the agent. The
  /// model reads the description of an error this throws.
  @MainActor func run(_ arguments: Arguments, _ context: ToolContext) async throws -> ToolResult

  /// Cleans up when the call is stopped while it waits, as `ToolResult.wait` made it.
  @MainActor func stopped(_ arguments: Arguments, _ context: ToolContext) async throws
}

public extension AgentTool {
  var runsAlone: Bool { false }
  var callers: Set<ToolCaller> { [.model, .tools] }
  var isDeferred: Bool { false }
  var outputLimits: ToolOutputLimits? { nil }
  var resultSchema: JSONSchema? { nil }

  @MainActor func stopped(_ arguments: Arguments, _ context: ToolContext) async throws {}
}

public enum ToolCaller: String, Sendable { case model, tools }

/// How much of a tool's output the model reads. What is `nil` is Pi's default.
public struct ToolOutputLimits: Encodable, Sendable {
  public enum Part: String, Encodable, Sendable { case head, tail }

  public var maxBytes: Int?
  public var maxLines: Int?
  /// Which part of longer output stays.
  public var retain: Part?

  public init(maxBytes: Int? = nil, maxLines: Int? = nil, retain: Part? = nil) {
    self.maxBytes = maxBytes
    self.maxLines = maxLines
    self.retain = retain
  }
}

/// Text or an image, in a prompt or in what a tool returns.
public enum AgentContent: Codable, Sendable {
  case text(String)
  case image(Data, mimeType: String)

  private enum CodingKeys: String, CodingKey { case type, text, data, mimeType }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    switch try container.decode(String.self, forKey: .type) {
    case "text":
      self = .text(try container.decode(String.self, forKey: .text))
    case "image":
      self = .image(
        try container.decode(Data.self, forKey: .data),
        mimeType: try container.decode(String.self, forKey: .mimeType)
      )
    case let type:
      throw DecodingError.dataCorruptedError(
        forKey: .type, in: container, debugDescription: "There is no content of type \(type)"
      )
    }
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case .text(let text):
      try container.encode("text", forKey: .type)
      try container.encode(text, forKey: .text)
    case .image(let data, let mimeType):
      try container.encode("image", forKey: .type)
      try container.encode(data.base64EncodedString(), forKey: .data)
      try container.encode(mimeType, forKey: .mimeType)
    }
  }
}

public struct ToolResult: Codable, Sendable {
  /// What the model reads.
  public var content: [AgentContent]
  public var isError: Bool
  /// For the transcript. The model never sees it.
  public var details: JSONValue?
  /// Ends the run without asking the model again.
  public var endsRun: Bool
  /// The result for a tool that called this one. It matches the tool's `resultSchema`.
  public var structured: JSONValue?
  /// Goes on in a new context that starts with this text, without the messages so far.
  public var handoff: String?
  /// Deferred tools to offer the model from now on.
  public var loadsTools: [String]?
  var park: Park?

  /// Whether there is no result yet, because the tool waits.
  public var isWaiting: Bool { park != nil }

  public init(
    _ content: [AgentContent], isError: Bool = false, details: JSONValue? = nil, endsRun: Bool = false,
    structured: JSONValue? = nil, handoff: String? = nil, loadsTools: [String]? = nil
  ) {
    self.content = content
    self.isError = isError
    self.details = details
    self.endsRun = endsRun
    self.structured = structured
    self.handoff = handoff
    self.loadsTools = loadsTools
  }

  /// Ends this run of the tool and runs it again with the same arguments when
  /// the wait is over, even after the app was closed. `ToolContext.wake` then
  /// says why, and `ToolContext.checkpoint` is what it kept.
  public static func wait(_ wait: AgentWait, checkpoint: some Encodable) throws -> ToolResult {
    var result = ToolResult([])
    result.park = Park(wait: wait, checkpoint: try .encoding(checkpoint))
    return result
  }

  public static func wait(_ wait: AgentWait) -> ToolResult {
    var result = ToolResult([])
    result.park = Park(wait: wait)
    return result
  }

  struct Park: Codable {
    var wait: AgentWait
    var checkpoint: JSONValue?

    private enum CodingKeys: String, CodingKey { case checkpoint }

    init(wait: AgentWait, checkpoint: JSONValue? = nil) {
      self.wait = wait
      self.checkpoint = checkpoint
    }

    init(from decoder: Decoder) throws {
      wait = try AgentWait(from: decoder)
      checkpoint = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(JSONValue.self, forKey: .checkpoint)
    }

    func encode(to encoder: Encoder) throws {
      try wait.encode(to: encoder)
      var container = encoder.container(keyedBy: CodingKeys.self)
      try container.encodeIfPresent(checkpoint, forKey: .checkpoint)
    }
  }

  public static func text(_ text: String) -> ToolResult { ToolResult([.text(text)]) }

  public static func error(_ text: String) -> ToolResult { ToolResult([.text(text)], isError: true) }
}

extension AgentTool {
  @MainActor
  func definition(_ functions: SwiftFunctions) throws -> [String: Any] {
    var definition: [String: Any] = [
      "name": name, "label": label, "description": description,
      "parameters": try JSONSerialization.jsonObject(with: Data(parameters.json.utf8)),
      "rerunsAfterRestart": rerunsAfterRestart, "runsAlone": runsAlone, "isDeferred": isDeferred,
      "callers": callers.map(\.rawValue).sorted(),
      "handler": functions.add(AgentHandler { (arguments: JSONValue, context: ToolContext) -> ToolResult in
        do {
          return try await run(decode(arguments), context)
        } catch {
          return .error(error.localizedDescription)
        }
      }),
      "cancel": functions.add(AgentHandler { (arguments: JSONValue, context: ToolContext) -> JSONValue in
        try await stopped(decode(arguments), context)
        return .null
      }),
    ]
    definition["outputLimits"] = try outputLimits.map {
      try JSONSerialization.jsonObject(with: JSONEncoder().encode($0))
    }
    definition["resultSchema"] = try resultSchema.map {
      try JSONSerialization.jsonObject(with: Data($0.json.utf8))
    }
    return definition
  }

  /// The arguments of a call, which already match the schema.
  private func decode(_ arguments: JSONValue) throws -> Arguments {
    try JSONDecoder().decode(Arguments.self, from: JSONEncoder().encode(arguments))
  }
}
