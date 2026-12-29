import PiKit

/// The last request and everything that came of it, read from a conversation's entries.
struct Turn: Equatable {
  enum Step: Equatable {
    case answer(String)
    case toolCall(name: String, output: String, isError: Bool)
  }

  var request: String?
  var steps: [Step] = []
  var failure: String?
  /// What the agent does now.
  var activity: String?

  init(_ view: ConversationView) {
    let start = view.entries.lastIndex { $0.kind == "pi.user" } ?? view.entries.endIndex
    for entry in view.entries[start...] {
      if let output = entry.toolOutput, let result = entry.messages.first {
        steps.append(.toolCall(name: result.toolName ?? "", output: output, isError: result.isError))
        continue
      }
      for message in entry.messages where !message.text.isEmpty {
        switch message.role {
        case .user: request = message.text
        case .assistant: steps.append(.answer(message.text))
        case .toolResult, .system: break
        }
      }
    }

    if view.live.run != nil {
      // An answer the model still writes is no entry yet.
      if let text = view.live.generation?.message?.text, !text.isEmpty {
        steps.append(.answer(text))
      }
      activity = view.live.tools.contains { $0.status != .done } ? "Changing the list" : "Thinking"
    } else if let runFailure = view.live.runFailure, runFailure.reason != "aborted" {
      failure = runFailure.detail ?? runFailure.reason
    }
  }
}
