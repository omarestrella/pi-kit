import Foundation
import Observation
import PiKit

struct RemovalQuestion: Identifiable {
  let id = UUID()
  let items: [String]
  fileprivate let answer: AsyncStream<Bool>.Continuation

  func answer(isAllowed: Bool) { answer.yield(isAllowed) }
}

/// The app's agent, made of PiKit's pieces: a harness with the app's tools and
/// extensions, and the one conversation the person has with it.
@MainActor
@Observable
final class ShoppingAgent {
  private(set) var list: [ShoppingItem] = []
  /// The conversation as Pi has it. `Turn` picks out what the panel shows.
  private(set) var view = ConversationView()
  var isBusy: Bool { view.live.run != nil || !view.inbox.isEmpty }

  /// What the `askFirst` extension waits to hear.
  private(set) var questions: [RemovalQuestion] = []
  private(set) var extensions: Set<OptionalExtension> = [.askFirst]
  /// The model that answers, or `nil` until there is one.
  private(set) var model: ModelChoice?
  var errorMessage: String?

  let keys = APIKeys()

  @ObservationIgnored private var models: Models?
  @ObservationIgnored private var harness: Harness?
  @ObservationIgnored private var conversation: Conversation?
  @ObservationIgnored private var updates: [Task<Void, Never>] = []

  // MARK: Opening

  /// The models of the saved keys.
  func availableModels() async throws -> [AgentModel] { try await connectedModels().available() }

  private func connectedModels() throws -> Models {
    if let models {
      return models
    }
    let models = try Models(credentials: keys, in: PiRuntime())
    self.models = models
    return models
  }

  /// Opens the agent with the model from last time, if there is one.
  func restore() async {
    guard harness == nil, let model = ModelChoice.saved else { return }
    await use(model)
  }

  func use(_ model: ModelChoice) async {
    ModelChoice.saved = model
    await perform {
      if self.harness == nil || self.model == .sample {
        try await self.open(self.connectedModels(), folder: .applicationSupportDirectory.appending(path: "PiKitDemo"))
      }
      try await self.answer(with: model)
    }
  }

  /// Plays a scripted conversation, without a model or a key. The tools and extensions are the real ones.
  func playSample() async {
    await perform {
      let folder = URL.temporaryDirectory.appending(path: "PiKitDemo-\(UUID().uuidString)")
      try await self.open(.scripted(Sample.turns, in: PiRuntime()), folder: folder)
      try await self.answer(with: .sample)
    }
    await submit(Sample.prompt)
  }

  private func open(_ models: Models, folder: URL) async throws {
    updates.forEach { $0.cancel() }
    await harness?.close()
    harness = nil
    view = ConversationView()

    let registry = try Registry(in: models.runtime)
    try registry.install(.shopping)
    for optional in extensions {
      try registry.install(agentExtension(optional))
    }

    let harness = try await Harness.open(
      SQLiteStorage(folder.appending(path: "Shopping.sqlite")), models: models, registry: registry
    )
    let conversation = try await harness.root()
    try harness.resume()
    self.harness = harness
    self.conversation = conversation
    updates = [
      Task { [weak self] in
        await self?.perform {
          for try await list in harness.values(of: .shoppingList) { self?.list = list }
        }
      },
      Task { [weak self] in
        await self?.perform {
          for try await view in conversation.watch() { self?.view = view }
        }
      },
    ]
  }

  private func answer(with model: ModelChoice) async throws {
    try await conversation?.configure(.init(
      model: .init(provider: model.provider, id: model.id), reasoning: model.reasoning
    ))
    self.model = model
  }

  // MARK: What the person does

  func submit(_ text: String) async {
    await perform { try await self.conversation?.submit(.input(text)) }
  }

  func stop() async {
    await perform { try await self.conversation?.abort() }
  }

  func toggle(_ item: ShoppingItem) async {
    await perform {
      try await self.harness?.update(.shoppingList) { list in
        guard let index = list.firstIndex(where: { $0.id == item.id }) else { return }
        list[index].isChecked.toggle()
      }
    }
  }

  /// Adds the extension to the open harness, or takes it out.
  func set(_ optional: OptionalExtension, isOn: Bool) async {
    await perform {
      if isOn {
        try self.harness?.registry.install(self.agentExtension(optional))
        self.extensions.insert(optional)
      } else {
        try self.harness?.registry.uninstall(optional.rawValue)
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

  private func perform(_ work: () async throws -> Void) async {
    do {
      try await work()
    } catch is CancellationError {
      // The harness was closed.
    } catch {
      errorMessage = error.localizedDescription
    }
  }
}
