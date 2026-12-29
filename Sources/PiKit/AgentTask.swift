import Foundation

/// Work that goes on after the app was closed, one saved step at a time.
///
///     struct Reminder: AgentTask {
///       enum Step: Codable { case wait, remind }
///
///       static let name = "reminder"
///
///       func start(_ date: Date) -> Step { .wait }
///
///       func run(_ step: Step, input date: Date, _ context: TaskContext) async throws -> TaskStep<Step, Bool> {
///         switch step {
///         case .wait: .wait(.until(date), then: .remind)
///         case .remind: .done(await notify())
///         }
///       }
///     }
///
/// List tasks in an extension's `tasks`, and start them from a tool, another
/// task, a hook or the app.
public protocol AgentTask {
  associatedtype Input: Codable & Sendable
  /// Where the work is, with everything it needs to go on. A step that the app
  /// closed on runs again, so it has to bear running twice. Keep the steps of
  /// older versions of the app decodable, or their work ends as failed.
  associatedtype Step: Codable
  associatedtype Output: Codable & Sendable

  /// Names the task in the database, so keep it.
  static var name: String { get }

  func start(_ input: Input) -> Step

  /// Does one step. Its Swift task is cancelled when the work is stopped, and
  /// throwing ends the work as failed. The next step has to differ from this one.
  @MainActor func run(_ step: Step, input: Input, _ context: TaskContext) async throws -> TaskStep<Step, Output>

  /// Cleans up after the work was stopped. `step` is where it was.
  @MainActor func stopped(at step: Step, input: Input, _ context: HookContext) async throws
}

public extension AgentTask {
  @MainActor func stopped(at step: Step, input: Input, _ context: HookContext) async throws {}

  /// Asks for this task in a hook.
  static func request(_ input: Input) throws -> TaskRequest {
    TaskRequest(task: name, input: try .encoding(input))
  }
}

/// What comes after one step of a task.
public enum TaskStep<Step: Codable, Output: Codable>: Encodable {
  case next(Step)
  case wait(AgentWait, then: Step)
  case done(Output)

  private enum CodingKeys: String, CodingKey { case kind, step, output }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case .next(let step):
      try container.encode("next", forKey: .kind)
      try container.encode(step, forKey: .step)
    case .wait(let wait, let step):
      // Brings its own kind.
      try wait.encode(to: encoder)
      try container.encode(step, forKey: .step)
    case .done(let output):
      try container.encode("done", forKey: .kind)
      try container.encode(output, forKey: .output)
    }
  }
}

/// A task that was started. Keep it in a step or checkpoint to find the task again.
public struct StartedTask<Output: Codable & Sendable>: Codable, Hashable, Identifiable, Sendable {
  public let id: Int
}

/// A task a hook asks Pi to run. Make one with `AgentTask.request(_:)`.
public struct TaskRequest: Encodable, Equatable, Sendable {
  let task: String
  let input: JSONValue
}

public enum TaskOutcome<Output: Codable & Sendable>: Decodable, Sendable {
  case completed(Output)
  case failed(String)
  case stopped

  private enum CodingKeys: String, CodingKey { case status, output, message }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self = switch try container.decode(String.self, forKey: .status) {
    case "completed": .completed(try container.decode(Output.self, forKey: .output))
    case "failed": .failed(try container.decode(String.self, forKey: .message))
    default: .stopped
    }
  }
}

extension TaskOutcome: Equatable where Output: Equatable {}

/// The output of a task that `onYield` asks for: whether the answer stands.
public enum AnswerDecision: Codable, Equatable, Sendable {
  case accept
  /// Sends the agent back to work with this message.
  case sendBack(String)

  private enum CodingKeys: String, CodingKey { case text = "continue" }

  public init(from decoder: Decoder) throws {
    let text = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(String.self, forKey: .text)
    self = text.map(Self.sendBack) ?? .accept
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    if case .sendBack(let text) = self { try container.encode(text, forKey: .text) }
  }
}

/// The output of a task that `afterTools` asks for: whether the run goes on.
public enum RoundDecision: Codable, Equatable, Sendable {
  case goOn
  case endRun

  private enum CodingKeys: String, CodingKey { case terminate }

  public init(from decoder: Decoder) throws {
    let ends = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(Bool.self, forKey: .terminate)
    self = ends == true ? .endRun : .goOn
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    if self == .endRun { try container.encode(true, forKey: .terminate) }
  }
}

// MARK: - The bridge

extension AgentTask {
  @MainActor
  func definition(_ add: (AgentHandler) -> String) -> JSONValue {
    [
      "name": .string(Self.name),
      "handler": .string(add(AgentHandler { (event: TaskEvent<Self>, context: TaskContext) in
        try await run(event.step ?? start(event.input), input: event.input, context)
      })),
      "stopped": .string(add(AgentHandler { (event: TaskEvent<Self>, context: HookContext) -> JSONValue in
        try await stopped(at: event.step ?? start(event.input), input: event.input, context)
        return .null
      })),
    ]
  }
}

private struct TaskEvent<Work: AgentTask>: Decodable {
  var input: Work.Input
  /// Missing before the first step.
  var step: Work.Step?
}
