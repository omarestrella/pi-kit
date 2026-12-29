import Foundation

public struct AgentError: LocalizedError, Equatable {
  public enum Code: String, Decodable, Sendable {
    /// The conversation is working, and the submission asked to be refused then.
    case busy
    /// The conversation is not working, and the submission asked to be refused then.
    case idle
    case failed
  }

  public let code: Code
  public let message: String

  public init(_ code: Code = .failed, _ message: String) {
    self.code = code
    self.message = message
  }

  public var errorDescription: String? { message }
}
