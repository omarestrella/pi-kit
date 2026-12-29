import Foundation

/// Where provider credentials are kept, each as pi-ai credential JSON:
/// `{"type":"api_key","key":"…"}` for an API key, or
/// `{"type":"oauth","access":"…","refresh":"…","expires":…}` for a sign-in,
/// which expires at a time in milliseconds since 1970 and can have fields of
/// the app's own. Back it with the Keychain.
@MainActor
public protocol AgentCredentials: AnyObject {
  /// `provider` is the `id` of a `ModelProvider`.
  func credential(for provider: String) -> String?
  /// Saves a credential Pi changed, or deletes it when `nil`.
  func saveCredential(_ credential: String?, for provider: String)
  /// Refreshes a sign-in that is about to expire, saves it, and returns it.
  func refreshCredential(for provider: String) async throws -> String
}

public extension AgentCredentials {
  /// For apps whose providers all take an API key.
  func refreshCredential(for provider: String) async throws -> String {
    throw AgentError(.failed, "\(provider) has no sign-in to refresh")
  }
}

/// One chat model of a provider.
public struct AgentModel: Decodable, Hashable, Sendable {
  public let provider: String
  public let id: String
  public let name: String
  /// The reasoning levels the model accepts, from `none` up to `max`.
  public let reasoning: [String]
  public let images: Bool
  public let contextWindow: Int
}

/// The models of some providers, and the credentials to use them with. Any
/// number of harnesses can share one.
@MainActor
public final class Models {
  public let runtime: PiRuntime
  let id: Int

  public convenience init(
    _ providers: [ModelProvider] = ModelProvider.builtIn, credentials: AgentCredentials, in runtime: PiRuntime
  ) throws {
    try self.init(providers, credentials: credentials, scripted: nil, in: runtime)
  }

  /// For tests: one model, `scripted/model`, that answers with these turns in order.
  public static func scripted(_ turns: [ScriptedTurn], in runtime: PiRuntime) throws -> Models {
    try Models([], credentials: NoCredentials(), scripted: turns, in: runtime)
  }

  private init(
    _ providers: [ModelProvider], credentials: AgentCredentials, scripted: [ScriptedTurn]?, in runtime: PiRuntime
  ) throws {
    self.runtime = runtime
    id = runtime.add(providers, credentials)
    var arguments: [String: JSONValue] = ["id": .int(id), "providers": try .encoding(providers)]
    arguments["scripted"] = try scripted.map { try .encoding($0) }
    try runtime.run("createModels", arguments)
  }

  isolated deinit { runtime.removeModels(id) }

  /// Those of every provider that is ready to use: one with a saved credential,
  /// or that needs none. They come in the order of the providers.
  public func available() async throws -> [AgentModel] {
    try await runtime.ask("availableModels", ["id": .int(id)])
  }

  /// A model by its id, whether or not its provider is ready to use.
  public func model(_ id: String, provider: String) throws -> AgentModel? {
    try runtime.run("model", ["id": .int(self.id), "provider": .string(provider), "model": .string(id)])
  }

  private final class NoCredentials: AgentCredentials {
    func credential(for _: String) -> String? { nil }
    func saveCredential(_: String?, for _: String) {}
  }
}

/// One turn of a scripted model, which stands in for a provider in tests.
public struct ScriptedTurn: Encodable, Sendable {
  struct ToolCall: Encodable {
    var name: String
    var arguments: JSONValue
  }

  var text: String?
  var toolCalls: [ToolCall] = []

  public static func text(_ text: String) -> ScriptedTurn { ScriptedTurn(text: text) }

  public static func tool(_ name: String, _ arguments: JSONValue = [:]) -> ScriptedTurn {
    tools([(name, arguments)])
  }

  /// Several calls in one response, which run at the same time.
  public static func tools(_ calls: [(name: String, arguments: JSONValue)]) -> ScriptedTurn {
    ScriptedTurn(toolCalls: calls.map { ToolCall(name: $0.name, arguments: $0.arguments) })
  }
}
