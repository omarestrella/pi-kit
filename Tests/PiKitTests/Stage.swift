import Foundation
import Testing
@testable import PiKit

@MainActor
final class Credentials: AgentCredentials {
  var saved: [String: String]

  init(_ saved: [String: String] = [:]) { self.saved = saved }

  func credential(for provider: String) -> String? { saved[provider] }
  func saveCredential(_ credential: String?, for provider: String) { saved[provider] = credential }
}

struct RollDice: AgentTool {
  struct Arguments: Decodable { var sides: Int }

  struct TooManySides: LocalizedError { var errorDescription: String? { "No dice has that many sides" } }

  let name = "roll_dice"
  let description = "Rolls a dice."
  let parameters = JSONSchema.object([.required("sides", .integer(minimum: 2))])
  let rerunsAfterRestart = true

  func run(_ arguments: Arguments, _: ToolContext) async throws -> ToolResult {
    guard arguments.sides <= 20 else {
      throw TooManySides()
    }
    return ToolResult([.text("Rolled \(arguments.sides)")], details: ["value": .integer(Int64(arguments.sides))])
  }
}

/// A folder and storage on disk, and one conversation that is there each time a harness opens it.
@MainActor
final class Stage {
  let root = FileManager.default.temporaryDirectory
    .appendingPathComponent("pi-kit-\(UUID().uuidString)", isDirectory: true)
  private(set) var logs: [String] = []
  private(set) var changed: [String] = []
  private(set) var conversation: Conversation!

  var folder: URL { root.appendingPathComponent("folder", isDirectory: true) }
  var storage: SQLiteStorage { SQLiteStorage(root.appendingPathComponent("storage/agent.sqlite")) }
  var errors: [String] { logs.filter { $0.hasPrefix("[error]") } }

  init() throws {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  }

  deinit { try? FileManager.default.removeItem(at: root) }

  func runtime() throws -> PiRuntime { try PiRuntime { [weak self] in self?.logs.append($0) } }

  /// Opens a harness with the dice, the file tools and `extensions`, on a scripted model.
  func open(
    _ extensions: [AgentExtension] = [], _ scripted: [ScriptedTurn] = [], resumes: Bool = true
  ) async throws -> Harness {
    let runtime = try runtime()
    return try await open(
      extensions, models: .scripted(scripted, in: runtime), resumes: resumes,
      environment: FolderEnvironment(folder) { [weak self] in self?.changed += $0 }
    )
  }

  func open(
    _ extensions: [AgentExtension] = [], models: Models, model: AgentState.Model = .init(provider: "scripted", id: "model"),
    resumes: Bool = true, environment: FolderEnvironment? = nil, settings: AgentSettings = .init()
  ) async throws -> Harness {
    let registry = try Registry(in: models.runtime)
    let identity = AgentExtension.Section("identity", isTagged: false) { _ in "You play games." }
    for item in [AgentExtension("app", tools: [RollDice()], sections: [identity]), .fileTools] + extensions {
      try registry.install(item)
    }
    let harness = try await Harness.open(
      storage, models: models, registry: registry, environment: environment, settings: settings
    )
    if let id = conversation?.id {
      conversation = try await harness.conversation(id)
    } else {
      conversation = try await harness.createConversation(.init(model: model))
    }
    if resumes {
      try harness.resume()
    }
    return harness
  }

  @discardableResult
  func submit(_ text: String = "Play") async throws -> Submission { try await conversation.submit(.input(text)) }

  private func messages(_ role: AgentMessage.Role) async throws -> [AgentMessage] {
    try await conversation.entries(limit: 1000).flatMap(\.messages).filter { $0.role == role }
  }

  /// What the tools returned.
  func results() async throws -> [AgentMessage] { try await messages(.toolResult) }

  /// The same without the tags for the model.
  func outputs() async throws -> [String] {
    try await conversation.entries(limit: 1000).compactMap(\.toolOutput)
  }

  func answers() async throws -> [String] { try await messages(.assistant).map(\.text).filter { !$0.isEmpty } }

  /// What the model reads next.
  func context() async throws -> String {
    try await conversation.messages().map(\.quotedString).joined(separator: "\n")
  }
}
