import Foundation

/// Pi's id for a conversation, which is the same each time the storage opens.
public struct ConversationID: RawRepresentable, Codable, Hashable, Sendable {
  public let rawValue: Int

  public init(rawValue: Int) { self.rawValue = rawValue }
}

/// One conversation of a harness. It is only a handle: Pi keeps the conversation.
///
/// Tools and tasks get handles too, which work while they run and have
/// everything but ``watch()`` and ``start(_:_:inBackground:)``.
@MainActor
public struct Conversation: Identifiable {
  public nonisolated let id: ConversationID
  let pi: PiLink

  private func ask<Reply: Decodable>(_ operation: String, _ arguments: [String: JSONValue] = [:]) async throws -> Reply {
    try await pi.ask(operation, arguments.merging(["conversation": .int(id.rawValue)]) { value, _ in value })
  }

  private func tell(_ operation: String, _ arguments: [String: JSONValue] = [:]) async throws {
    let _: JSONValue = try await ask(operation, arguments)
  }

  // MARK: Setup

  public func configure(_ settings: ConversationSettings) async throws {
    try await tell("configure", ["settings": .encoding(settings)])
  }

  /// How the conversation is set up now.
  public func agent() async throws -> AgentState { try await ask("agent") }

  // MARK: Work

  /// Hands something to the conversation, which starts to work on it. The same
  /// request id is never submitted twice.
  @discardableResult
  public func submit(_ draft: SubmissionDraft) async throws -> Submission {
    Submission(id: try await ask("submit", ["submission": .encoding(draft)]), pi: pi)
  }

  /// Stops the current work and withdraws what is queued.
  public func abort(includingBackground: Bool = false) async throws {
    try await tell("abort", ["background": .bool(includingBackground)])
  }

  public func waitForIdle() async throws { try await tell("waitForConversation") }

  /// Starts a task of an installed extension. Unless it runs in the
  /// background, the conversation is busy until it ends and ``abort(includingBackground:)`` stops it.
  public func start<Work: AgentTask>(
    _ task: Work.Type, _ input: Work.Input, inBackground: Bool = false
  ) async throws -> StartedTask<Work.Output> {
    StartedTask(id: try await ask("startTask", [
      "task": .string(Work.name), "input": .encoding(input), "background": .bool(inBackground),
    ]))
  }

  // MARK: History

  /// The conversation now, then after each change, until the harness closes.
  /// Changes in quick succession can arrive as one.
  public func watch() -> AsyncThrowingStream<ConversationView, any Error> {
    var view = ConversationView()
    return pi.follow("watchConversation", { ["conversation": .int(id.rawValue)] }) { (change: ConversationView) in
      view.entries += change.entries
      view.before = view.before ?? change.before
      view.live = change.live
      view.inbox = change.inbox
      return view
    }
  }

  /// The history. `from` and `to` are entry ids, both included.
  public func entries(
    from: Int? = nil, to: Int? = nil, newestFirst: Bool = false, limit: Int = 100
  ) async throws -> [AgentEntry] {
    try await pi.entries(in: id, from: from, to: to, newestFirst: newestFirst, limit: limit)
  }

  /// The messages the model would read next, in pi-ai's format.
  public func messages() async throws -> [JSONValue] { try await ask("messages") }

  public func usage() async throws -> AgentUsage { try await ask("conversationUsage") }

  /// A new conversation with this one's history, up to and with the entry `entryID`, or all of it.
  public func fork(at entryID: Int? = nil) async throws -> Conversation {
    Conversation(id: try await ask("fork", entryID.map { ["entry": .int($0)] } ?? [:]), pi: pi)
  }

  /// Lets the model forget the messages so far. It reads `handoff` first
  /// instead. The history stays.
  public func reset(handoff: String? = nil) async throws {
    try await tell("reset", handoff.map { ["handoff": .string($0)] } ?? [:])
  }

  /// Replaces older messages with a summary now, and waits for it. `false`
  /// means there was nothing to summarize.
  @discardableResult
  public func compact(instructions: String? = nil) async throws -> Bool {
    try await ask("compact", instructions.map { ["instructions": .string($0)] } ?? [:])
  }
}

/// Something to hand to a conversation.
public struct SubmissionDraft: Encodable, Sendable {
  public enum WhenBusy: String, Encodable, Sendable {
    /// Runs after the current work.
    case followUp
    /// Joins the current work at its next step.
    case steer
    /// Throws an `AgentError` with the code `busy`.
    case reject
  }

  public enum WhenIdle: Sendable {
    /// Starts the conversation working.
    case run
    /// Throws an `AgentError` with the code `idle`.
    case reject
  }

  /// What an abort does with it while it is queued.
  public enum OnAbort: Sendable { case withdraw, keep }

  /// What an input is in the history, with data for the app. The model does not read it.
  public struct Entry: Encodable, Sendable {
    public var kind: String
    public var data: JSONValue?

    public init(kind: String, data: JSONValue? = nil) {
      self.kind = kind
      self.data = data
    }
  }

  private enum Kind {
    case input([AgentContent], WhenBusy, WhenIdle, OnAbort, Entry?)
    case write(Entry, text: String?)
    case `continue`
  }

  private let kind: Kind
  private let requestID: String?

  /// Something for the model to answer. Without an `entry` it is `pi.user` in the history.
  public static func input(
    _ content: [AgentContent], requestID: String? = nil, whenBusy: WhenBusy = .followUp, whenIdle: WhenIdle = .run,
    onAbort: OnAbort = .withdraw, entry: Entry? = nil
  ) -> SubmissionDraft {
    SubmissionDraft(kind: .input(content, whenBusy, whenIdle, onAbort, entry), requestID: requestID)
  }

  public static func input(
    _ text: String, requestID: String? = nil, whenBusy: WhenBusy = .followUp, whenIdle: WhenIdle = .run,
    onAbort: OnAbort = .withdraw, entry: Entry? = nil
  ) -> SubmissionDraft {
    input(
      [.text(text)], requestID: requestID, whenBusy: whenBusy, whenIdle: whenIdle, onAbort: onAbort, entry: entry
    )
  }

  /// An entry of the app's own, which starts no work. With `text`, the model reads that as a message.
  public static func write(
    kind: String, data: JSONValue? = nil, text: String? = nil, requestID: String? = nil
  ) -> SubmissionDraft {
    SubmissionDraft(kind: .write(Entry(kind: kind, data: data), text: text), requestID: requestID)
  }

  /// Goes on with work that failed or was stopped, without new input. A busy
  /// conversation refuses it.
  public static func `continue`(requestID: String? = nil) -> SubmissionDraft {
    SubmissionDraft(kind: .continue, requestID: requestID)
  }

  private enum CodingKeys: String, CodingKey {
    case type, requestID, content, whenBusy, whenIdle, onAbort, entry, kind, data, text
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encodeIfPresent(requestID, forKey: .requestID)
    switch kind {
    case .input(let content, let whenBusy, let whenIdle, let onAbort, let entry):
      try container.encode("input", forKey: .type)
      try container.encode(content, forKey: .content)
      try container.encode(whenBusy, forKey: .whenBusy)
      if whenIdle == .reject { try container.encode("reject", forKey: .whenIdle) }
      if onAbort == .keep { try container.encode("keep", forKey: .onAbort) }
      try container.encodeIfPresent(entry, forKey: .entry)
    case .write(let entry, let text):
      try container.encode("write", forKey: .type)
      try container.encode(entry.kind, forKey: .kind)
      try container.encodeIfPresent(entry.data, forKey: .data)
      try container.encodeIfPresent(text, forKey: .text)
    case .continue:
      try container.encode("continue", forKey: .type)
    }
  }
}

/// Something a conversation took on.
@MainActor
public struct Submission: Identifiable {
  public enum AbortResult: String, Decodable, Sendable {
    case aborted
    /// The conversation already works on it. Abort the conversation instead.
    case alreadyPlaced = "already_placed"
    case settled
    case notFound = "not_found"
  }

  public nonisolated let id: Int
  let pi: PiLink

  /// Waits for the answer, or for the reason there is none.
  public func wait() async throws -> AgentAnswer { try await pi.ask("settlement", ["id": .int(id)]) }

  /// Withdraws it while it is queued.
  @discardableResult
  public func abort() async throws -> AbortResult { try await pi.ask("abortSubmission", ["id": .int(id)]) }
}

/// How a submission ended.
public struct AgentAnswer: Decodable, Equatable, Sendable {
  /// The answer, or `nil` when there is none.
  public let text: String?
  /// `answer`, or why there is none, such as `aborted`, `model_error` or `turn_limit`.
  public let reason: String
  public let detail: String?

  private enum CodingKeys: String, CodingKey { case text = "answer", reason, detail }
}
