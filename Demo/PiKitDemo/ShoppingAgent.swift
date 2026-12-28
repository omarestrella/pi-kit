import Foundation
import Observation
import PiKit

struct RemovalQuestion: Identifiable {
  let id = UUID()
  let items: [String]
  fileprivate let answer: AsyncStream<Bool>.Continuation

  func answer(isAllowed: Bool) { answer.yield(isAllowed) }
}

/// Opens the agent, sends it prompts, and keeps what the views show.
@MainActor
@Observable
final class ShoppingAgent {
  private(set) var list: [ShoppingItem] = []
  private(set) var rows: [TranscriptRow] = []
  /// The last request and everything that came of it.
  var latestTurn: ArraySlice<TranscriptRow> {
    let request = rows.lastIndex { if case .user = $0 { true } else { false } }
    return rows[(request ?? rows.startIndex)...]
  }

  private(set) var status = AgentStatus(busy: false)
  /// What the `askFirst` extension waits to hear.
  private(set) var questions: [RemovalQuestion] = []
  private(set) var extensions: Set<OptionalExtension> = [.askFirst]
  /// The model that answers, or `nil` until there is one.
  private(set) var model: ModelChoice?
  var errorMessage: String?

  let keys = APIKeys()

  @ObservationIgnored private var agent: PiAgent?
  @ObservationIgnored private var listUpdates: Task<Void, Never>?
  private let conversationID = "shopping"

  // MARK: Opening

  /// Opens the agent with the model from last time, if there is one.
  func restore() async {
    guard agent == nil, let model = ModelChoice.saved else { return }
    await use(model)
  }

  func use(_ model: ModelChoice) async {
    ModelChoice.saved = model
    // The model comes with each prompt, so an open agent can go on.
    if agent != nil, self.model != .sample {
      self.model = model
      return
    }
    await open(model, folder: .applicationSupportDirectory.appending(path: "PiKitDemo"), credentials: keys)
  }

  /// Plays a scripted conversation, without a model or a key. The tools and extensions are the real ones.
  func playSample() async {
    let folder = URL.temporaryDirectory.appending(path: "PiKitDemo-\(UUID().uuidString)")
    await open(.sample, folder: folder, credentials: SampleKey(), scripted: Sample.turns)
    await submit(Sample.prompt)
  }

  private func open(
    _ model: ModelChoice, folder: URL, credentials: AgentCredentials, scripted: [PiAgent.ScriptedTurn]? = nil
  ) async {
    listUpdates?.cancel()
    await agent?.close()
    agent = nil
    rows = []

    await perform {
      let files = folder.appending(path: "Files")
      try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
      let agent = try await PiAgent(
        .init(
          folder: files, storage: folder.appending(path: "Agent"),
          instructions: """
          You keep a shopping list with the person. Change it with your tools when they ask, and answer in a \
          sentence or two. They see the list, so don't repeat it.
          """,
          tools: [AddItems(), RemoveItems()],
          extensions: [.listInPrompt] + OptionalExtension.allCases.filter(self.extensions.contains).map(self.agentExtension),
          // This agent has no use for files, so it goes without PiKit's tools for them.
          hasFileTools: false
        ),
        credentials: credentials,
        events: .init(transcript: { [weak self] in self?.apply($0) }),
        scripted: scripted
      )
      self.agent = agent
      self.model = model
      self.listUpdates = Task { [weak self] in await self?.followList(of: agent) }
      try await agent.watch(conversationID: self.conversationID)
    }
  }

  // MARK: What the person does

  func submit(_ text: String) async {
    guard let model else { return }
    await perform {
      _ = try await self.agent?.submit(AgentPrompt(
        conversationID: self.conversationID, requestID: UUID().uuidString, text: text,
        provider: model.provider, modelID: model.id, reasoning: model.reasoning
      ))
    }
  }

  func stop() async {
    await perform { try await self.agent?.stop(conversationID: self.conversationID) }
  }

  func toggle(_ item: ShoppingItem) async {
    await perform {
      try await self.agent?.update(.shoppingList) { list in
        guard let index = list.firstIndex(where: { $0.id == item.id }) else { return }
        list[index].isChecked.toggle()
      }
    }
  }

  /// Adds the extension to the open agent, or takes it out.
  func set(_ optional: OptionalExtension, isOn: Bool) async {
    await perform {
      if isOn {
        try await self.agent?.install(self.agentExtension(optional))
        self.extensions.insert(optional)
      } else {
        try await self.agent?.uninstall(extensionNamed: optional.rawValue)
        self.extensions.remove(optional)
      }
    }
  }

  private func agentExtension(_ optional: OptionalExtension) -> AgentExtension {
    switch optional {
    case .askFirst: .askFirst { [weak self] items in await self?.ask(toRemove: items) ?? false }
    case .expressLane: .expressLane
    }
  }

  // MARK: What the agent does

  /// Shows the question and waits for the answer. Stopping the agent ends the wait.
  private func ask(toRemove items: [String]) async -> Bool {
    let (answers, answer) = AsyncStream<Bool>.makeStream()
    let question = RemovalQuestion(items: items, answer: answer)
    questions.append(question)
    defer { questions.removeAll { $0.id == question.id } }
    for await isAllowed in answers {
      return isAllowed
    }
    return false
  }

  /// Gets the list now, and again after each change.
  private func followList(of agent: PiAgent) async {
    await perform {
      for try await list in agent.values(of: .shoppingList) {
        self.list = list
      }
    }
  }

  private func apply(_ update: TranscriptUpdate) {
    if update.reset {
      rows = []
    }
    rows.removeAll { update.removed.contains($0.id) }
    for row in update.rows {
      if let index = rows.firstIndex(where: { $0.id == row.id }) {
        rows[index] = row
      } else if let previous = update.after[row.id] {
        let index = rows.firstIndex { $0.id == previous }
        rows.insert(row, at: index.map { $0 + 1 } ?? 0)
      } else {
        rows.append(row)
      }
    }
    status = update.status
  }

  private func perform(_ work: () async throws -> Void) async {
    do {
      try await work()
    } catch is CancellationError {
      // The agent was closed.
    } catch {
      errorMessage = error.localizedDescription
    }
  }
}
