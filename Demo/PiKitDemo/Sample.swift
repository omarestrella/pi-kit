import PiKit

/// A conversation with the model's side written in advance.
enum Sample {
  static let prompt = "Make a list for tacos, then take off the limes. I have some."

  static let turns: [PiAgent.ScriptedTurn] = [
    .tool("add_items", ["items": ["Tortillas", "Ground beef", "Cheddar", "Limes"]]),
    .tool("remove_items", ["items": ["Limes"]]),
    .text("Your taco list is ready."),
  ]
}

extension ModelChoice {
  /// The name PiKit gives the scripted model.
  static let sample = ModelChoice(provider: "scripted", id: "model", name: "Sample", reasoning: "none")
}

/// The scripted model asks for a key like any other, but never uses it.
final class SampleKey: AgentCredentials {
  func credential(for provider: String) -> String? { #"{"type":"api_key","key":"sample"}"# }

  func saveCredential(_ credential: String?, for provider: String) {}
}
