import Foundation

/// Where models come from: a service Pi knows, or one the app describes.
///
///     ModelProvider(
///       id: "ollama", name: "Ollama", baseURL: URL(string: "http://mac.local:11434/v1")!,
///       api: .openAICompletions, needsCredential: false
///     ) {
///       [.init(id: "gpt-oss:20b", name: "GPT-OSS 20B", contextWindow: 131_072, maxOutputTokens: 32_000)]
///     }
///
/// `AgentCredentials` keeps its key or sign-in under `id`, and a conversation's
/// settings name the provider with it.
public struct ModelProvider: Sendable {
  /// The request format of a provider the app describes.
  public enum API: String, Encodable, Sendable {
    case openAIResponses = "openai-responses"
    /// Chat completions, which most other services and local servers have.
    case openAICompletions = "openai-completions"
    case anthropicMessages = "anthropic-messages"
  }

  public struct Model: Encodable, Equatable, Sendable {
    /// US dollars for a million tokens.
    public struct Cost: Encodable, Equatable, Sendable {
      public var input: Double
      public var output: Double
      public var cacheRead: Double
      public var cacheWrite: Double

      public init(input: Double, output: Double, cacheRead: Double = 0, cacheWrite: Double = 0) {
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.cacheWrite = cacheWrite
      }
    }

    /// What the service calls it.
    public var id: String
    public var name: String
    /// The reasoning levels it accepts: `none`, `minimal`, `low`, `medium`,
    /// `high`, `xhigh` and `max`. Without `none`, it always reasons.
    public var reasoning: [String]
    /// Whether it reads images.
    public var images: Bool
    /// In tokens. The agent shortens a conversation that comes near it.
    public var contextWindow: Int
    public var maxOutputTokens: Int
    /// For `Harness.usage()`. Without it, requests count as free.
    public var cost: Cost?
    /// What sets the service apart from others with its API, in the
    /// [`compat` format of pi-ai](https://github.com/earendil-works/pi/tree/main/packages/ai#openai-compatibility-settings).
    public var compat: JSONValue?

    public init(
      id: String, name: String, reasoning: [String] = ["none"], images: Bool = false, contextWindow: Int,
      maxOutputTokens: Int, cost: Cost? = nil, compat: JSONValue? = nil
    ) {
      self.id = id
      self.name = name
      self.reasoning = reasoning
      self.images = images
      self.contextWindow = contextWindow
      self.maxOutputTokens = maxOutputTokens
      self.cost = cost
      self.compat = compat
    }

    private enum CodingKeys: String, CodingKey {
      case id, name, reasoning, images, contextWindow, maxOutputTokens = "maxTokens", cost, compat
    }
  }

  private struct Service: Encodable {
    var name: String
    var baseUrl: URL
    var api: API
    var needsCredential: Bool
    var headers: [String: String]?
  }

  public let id: String
  /// The models it has now. Pi knows those of its own providers.
  let models: @MainActor @Sendable () -> [Model]
  private let service: Service?

  private init(builtIn id: String) {
    self.id = id
    models = { [] }
    service = nil
  }

  /// `models` is asked whenever the agent needs the list, so it can change, such
  /// as after a sign-in. Without `needsCredential` the service is always ready,
  /// like a server on the local network.
  public init(
    id: String, name: String, baseURL: URL, api: API, needsCredential: Bool = true,
    headers: [String: String]? = nil, models: @escaping @MainActor @Sendable () -> [Model]
  ) {
    self.id = id
    self.models = models
    service = Service(
      name: name, baseUrl: baseURL, api: api, needsCredential: needsCredential, headers: headers
    )
  }

  // Pi brings the models of these, with their limits and prices. They take an API key.
  public static let openAI = ModelProvider(builtIn: "openai")
  public static let anthropic = ModelProvider(builtIn: "anthropic")
  public static let openRouter = ModelProvider(builtIn: "openrouter")

  public static let builtIn = [openAI, anthropic, openRouter]
}

extension ModelProvider: Encodable {
  private enum CodingKeys: String, CodingKey { case id, builtIn }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(id, forKey: .id)
    try container.encode(service == nil, forKey: .builtIn)
    try service?.encode(to: encoder)
  }
}
